require "tana/server/listener"
require "fileutils"
require "json"
require "socket"

module Tana
  class Server
    # Local UNIX-socket control plane for inspecting stats and triggering
    # operational actions (status, stats, restart, reload, threads, stop)
    # without exposing metrics on TCP or looking up PIDs.
    class Control
      ACTIONS = ["status", "stats", "restart", "reload", "threads", "stop"].freeze
      MAX_LINE = 256
      WRITE_TIMEOUT = 1.0

      def self.send_command(path, command, timeout: 5.0)
        sock = UNIXSocket.new(path)
        sock.timeout = timeout if sock.respond_to?(:timeout=)
        begin
          sock.write("#{command}\n")
          sock.gets || ""
        ensure
          sock.close unless sock.closed?
        end
      end

      def initialize(path, server: nil, lifecycle: nil, cluster: nil)
        @path = path
        @server = server
        @lifecycle = lifecycle
        @cluster = cluster
        @socket = nil
        @socket_dev = nil
        @socket_ino = nil
        @thread = nil
        @stopping = false
      end

      def start(replace: false)
        dir = File.dirname(@path)
        FileUtils.mkdir_p(dir) unless dir == "." || Dir.exist?(dir)
        if replace
          tmp = File.join(dir, ".t#{Process.pid}")
          if tmp.bytesize < 104
            File.unlink(tmp) if File.exist?(tmp)
            @socket = Server::Listener.bind_unix(tmp)
            File.rename(tmp, @path)
          else
            File.unlink(@path) if File.exist?(@path) && File.socket?(@path)
            @socket = Server::Listener.bind_unix(@path)
          end
        else
          if File.exist?(@path) && File.socket?(@path)
            raise Errno::EADDRINUSE, "control socket already active: #{@path}" if socket_live?(@path)

            File.unlink(@path)
          end
          @socket = Server::Listener.bind_unix(@path)
        end
        stat = File.stat(@path)
        @socket_dev = stat.dev
        @socket_ino = stat.ino
        @thread = Thread.new { accept_loop }
        @path
      end

      private

      def socket_live?(path)
        probe = UNIXSocket.new(path)
        probe.close
        true
      rescue Errno::ECONNREFUSED, Errno::ENOENT
        false
      rescue SystemCallError
        true
      end

      public

      # The forked worker has no control thread. The supervisor owns the path.
      def close_in_worker
        @socket&.close
        @client&.close
      end

      def stop
        @stopping = true
        @socket&.close unless @socket&.closed?
        @thread&.join(1.0)
        if @path && @socket_ino && File.exist?(@path) && File.socket?(@path)
          stat = File.stat(@path)
          File.unlink(@path) if stat.dev == @socket_dev && stat.ino == @socket_ino
        end
      rescue IOError, SystemCallError
        nil
      end

      private

      def accept_loop
        until @stopping
          begin
            @client = @socket.accept
          rescue Errno::ECONNABORTED, Errno::ECONNRESET
            next
          rescue IOError, SystemCallError
            break if @stopping || @socket.closed?

            sleep(0.05)
            next
          end
          handle(@client)
          @client = nil
        end
      end

      def handle(client)
        client.timeout = 2.0 if client.respond_to?(:timeout=)
        line = client.gets("\n", MAX_LINE)
        cmd = line ? line.strip.downcase : ""
        payload = dispatch(cmd)
        write_reply(client, "#{JSON.generate(payload)}\n")
      rescue IOError, SystemCallError
        nil
      ensure
        begin
          client.close unless client.closed?
        rescue IOError, SystemCallError
          nil
        end
      end

      def write_reply(client, bytes)
        deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + WRITE_TIMEOUT
        offset = 0
        while offset < bytes.bytesize
          return if Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline

          piece = offset == 0 ? bytes : bytes.byteslice(offset, bytes.bytesize - offset)
          written = client.write_nonblock(piece, exception: false)
          if written == :wait_writable
            left = deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
            return unless left > 0.0 && client.wait_writable(left)
          else
            offset += written
          end
        end
      end

      def dispatch(cmd)
        case cmd
        when "status"
          if @cluster
            pids = @cluster.worker_pids
            { "ok" => true, "pid" => Process.pid, "workers_live" => pids.length, "workers_configured" => @cluster.worker_count }
          else
            { "ok" => true, "pid" => Process.pid, "healthy" => @server ? @server.healthy? : true }
          end
        when "stats"
          if @cluster
            { "ok" => true, "stats" => @cluster.stats }
          elsif @server
            data = {}
            data["mode"] = "reactor" if @server.respond_to?(:on_reactor?)
            @server.stats.each { |name, value| data[name] = value }
            data["events"] = @server.counters.events_snapshot
            { "ok" => true, "stats" => data }
          else
            { "ok" => false, "error" => "no server attached" }
          end
        when "restart"
          if @cluster
            @cluster.rolling_restart
            { "ok" => true, "action" => "restart" }
          else
            { "ok" => false, "error" => "restart requires cluster mode" }
          end
        when "reload"
          if @cluster&.reloadable?
            @cluster.reload_tls
            { "ok" => true, "action" => "reload" }
          elsif @lifecycle&.reloadable?
            @lifecycle.reload
            { "ok" => true, "action" => "reload" }
          else
            { "ok" => false, "error" => "reload unavailable" }
          end
        when "threads"
          if @cluster
            @cluster.dump_threads
            { "ok" => true, "action" => "threads" }
          elsif @lifecycle
            @lifecycle.dump_threads
            { "ok" => true, "action" => "threads" }
          else
            { "ok" => false, "error" => "threads unavailable" }
          end
        when "stop"
          if @cluster
            @cluster.stop
            { "ok" => true, "action" => "stop" }
          elsif @lifecycle
            @lifecycle.stop
            { "ok" => true, "action" => "stop" }
          else
            { "ok" => false, "error" => "stop unavailable" }
          end
        else
          { "ok" => false, "error" => "unknown command #{cmd.inspect}" }
        end
      end
    end
  end
end
