require "socket"

module Tana
  class Server
    # The accept loop of one listening socket.
    class Listener
      BIND_MUTEX = Mutex.new

      def self.bind_unix(path, mode: 0o600)
        raise ArgumentError, "invalid socket permissions" unless mode.is_a?(Integer) && mode.between?(0, 0o777)

        BIND_MUTEX.synchronize do
          mask = File.umask(0o777)
          begin
            socket = UNIXServer.new(path)
            File.chmod(mode, path)
            socket
          rescue SystemCallError
            socket&.close
            raise
          ensure
            File.umask(mask)
          end
        end
      end

      MAPPED = "::ffff:".freeze

      # The address of a TCP peer as the server shows and matches it:
      # an IPv6 address with its zone id removed, and an IPv4-mapped
      # IPv6 address (::ffff:192.0.2.1, the peer of an IPv4 client on a
      # listener on ::) as the IPv4 address.
      #: (String) -> String
      def self.peer_address(address)
        zone = address.index("%")
        address = address.byteslice(0, zone) unless zone.nil?
        if address.start_with?(MAPPED) && address.include?(".")
          return address.byteslice(MAPPED.bytesize, address.bytesize - MAPPED.bytesize)
        end

        address
      end

      # Below this size a refused send buffer keeps the system default.
      MIN_SEND_BUFFER = 8_192

      # Sets SO_SNDBUF and returns the size the system took, or 0 with
      # the default kept. NetBSD refuses a size above a share of
      # kern.sbmax with ENOBUFS, so the size is halved until it fits.
      # @rbs return: Integer
      def self.send_buffer(io, size)
        while size >= MIN_SEND_BUFFER
          begin
            io.setsockopt(Socket::SOL_SOCKET, Socket::SO_SNDBUF, size)
            return size
          rescue Errno::ENOBUFS
            size /= 2
          end
        end
        0
      end

      # socket is the listening socket. The signature is left to
      # inference.
      # @rbs return: void
      def initialize(server, socket, unix, unlink = unix)
        @server = server
        @socket = socket
        @unix = unix
        @unlink = unlink
        @thread = nil
      end

      #: () -> void
      def start
        @thread = Thread.new { accept_loop }
      end

      # Overridden by TLS::Listener to swap its SSLContext in place.
      # @rbs return: void
      def reload_tls(_context)
        nil
      end

      #: () -> void
      def stop
        path = @unlink ? @socket.path : nil
        @socket.close
        @thread&.join(1.0)
        File.unlink(path) if path && File.socket?(path)
      rescue IOError, SystemCallError
        nil
      end

      private

      #: () -> void
      def accept_loop
        each_accepted do |io, address|
          @server.accepted(io, address)
          # Give the reader a turn before taking more work from the shared socket.
          Thread.pass if @server.config.worker_id >= 0
        end
      end

      # @rbs return: void
      def each_accepted
        while true
          begin
            # A blocking accept that stop interrupts can drop the socket
            # it took, and the kernel resets that connection at exit.
            begin
              io = @socket.accept_nonblock
            rescue IO::WaitReadable
              @socket.wait_readable
              next
            end
          rescue Errno::ECONNABORTED, Errno::ECONNRESET
            next
          rescue IOError, SystemCallError
            break if @socket.closed?

            @server.counters.count("refused.accept")
            sleep(0.05)
            next
          end
          begin
            Listener.send_buffer(io, @server.config.send_buffer_size)
            address = nil
            unless @unix
              io.setsockopt(Socket::IPPROTO_TCP, Socket::TCP_NODELAY, 1)
              address = Listener.peer_address(io.remote_address.ip_address)
            end
            yield io, address
          rescue StandardError => e
            @server.counters.count("refused.accept")
            @server.error(e, "accept") unless e.is_a?(IOError) || e.is_a?(SystemCallError)
            io.close unless io.closed?
          end
        end
      end
    end
  end
end
