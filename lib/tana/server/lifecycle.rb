require "socket"
require "tana/server"
require "tana/server/descriptors"

module Tana
  class Server
    # Runs a server in one process until SIGTERM or SIGINT, then drains
    # it. Reports readiness, liveness and shutdown with the systemd
    # notify protocol (READY=1, WATCHDOG=1, STOPPING=1), and appends the
    # same messages to a file when one is given.
    class Lifecycle
      TICK = 1.0

      # notify_socket is the value of NOTIFY_SOCKET, or nil.
      # watchdog_usec is the value of WATCHDOG_USEC as an Integer, or 0.
      #: (Server, ?notify_socket: String?, ?watchdog_usec: Integer, ?notify_file: String?, ?on_reload: untyped, ?dump_io: untyped) -> void
      def initialize(server, notify_socket: nil, watchdog_usec: 0, notify_file: nil, on_reload: nil, dump_io: $stderr)
        @server = server
        @notify_socket = notify_socket
        @watchdog_interval = watchdog_usec > 0 ? watchdog_usec / 2_000_000.0 : 0.0
        @notify_file = notify_file
        @on_reload = on_reload
        @dump_io = dump_io
        @reader, @writer = IO.pipe
      end

      # Starts the server, waits for a signal or for stop, then drains
      # the server. Returns after the drain.
      #: (?trap: bool) -> void
      def run(trap: true)
        if trap
          Signal.trap("TERM") { stop }
          Signal.trap("INT") { stop }
          Signal.trap("HUP") { reload if @on_reload }
          Signal.trap("TTIN") { dump_threads } if Signal.list.key?("TTIN")
          Signal.trap("INFO") { dump_threads } if Signal.list.key?("INFO")
        end
        warning = Descriptors.fit(@server.config, reactor: @server.respond_to?(:on_reactor?))
        $stderr.write(warning) if warning
        @server.start
        notify("READY=1")
        interval = @watchdog_interval > 0.0 && @watchdog_interval < TICK ? @watchdog_interval : TICK
        last_ping = 0.0
        stopping = false
        until stopping
          if @reader.wait_readable(interval)
            bytes = @reader.read_nonblock(64, exception: false)
            if bytes.nil?
              stopping = true
            elsif bytes != :wait_readable
              i = 0
              while i < bytes.bytesize
                b = bytes.getbyte(i)
                if b == 0x78 # "x"
                  stopping = true
                  break
                elsif b == 0x68 && @on_reload # "h"
                  begin
                    @on_reload.call
                  rescue StandardError => e
                    @server.error(e, "reload")
                  end
                elsif b == 0x74 # "t"
                  write_thread_dump
                end
                i += 1
              end
            end
            next
          end

          raise "server thread exited" if @server.respond_to?(:alive?) && !@server.alive?

          Process.setproctitle(@server.counters.title)
          now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
          next if @watchdog_interval <= 0.0 || now - last_ping < @watchdog_interval || @server.pool.stuck?

          notify("WATCHDOG=1")
          last_ping = now
        end
        notify("STOPPING=1")
        @server.drain
      ensure
        @reader.close unless @reader.closed?
        @writer.close unless @writer.closed?
      end

      # Ends run. Safe in a signal handler.
      #: () -> void
      def stop
        @writer.write_nonblock("x", exception: false) unless @writer.closed?
      rescue IOError
        nil
      end

      def reloadable?
        !@on_reload.nil?
      end

      # Triggers the on_reload callback on the lifecycle loop. Safe in a signal handler.
      #: () -> void
      def reload
        @writer.write_nonblock("h", exception: false) unless @writer.closed?
      rescue IOError
        nil
      end

      # Triggers a live dump of all thread backtraces. Safe in a signal handler.
      #: () -> void
      def dump_threads
        @writer.write_nonblock("t", exception: false) unless @writer.closed?
      rescue IOError
        nil
      end

      private

      #: () -> void
      def write_thread_dump
        out = String.new("tana: thread dump (pid #{Process.pid}, #{Thread.list.length} threads)\n")
        Thread.list.each do |thread|
          label = thread.name ? "#{thread.name} (#{thread.inspect})" : thread.inspect
          out << "  #{label} status=#{thread.status}\n"
          bt = thread.backtrace
          if bt
            bt.each { |frame| out << "    #{frame}\n" }
          end
        end
        @dump_io.write(out)
      rescue IOError, SystemCallError
        nil
      end

      #: (String) -> void
      def notify(message)
        file = @notify_file
        File.write(file, "#{message}\n", mode: "a") if file
        path = @notify_socket
        return if path.nil? || path.empty?

        # A leading "@" is an abstract socket of Linux.
        path = "\0#{path.byteslice(1, path.bytesize - 1)}" if path.start_with?("@")
        socket = Socket.new(:UNIX, :DGRAM)
        begin
          socket.send(message, 0, Socket.pack_sockaddr_un(path))
        ensure
          socket.close
        end
      rescue SystemCallError, ArgumentError => e
        @server.error(e, "notify")
      end
    end
  end
end
