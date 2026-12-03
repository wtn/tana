require "socket"

module Tana
  class Server
    # The accept loop of one listening socket.
    class Listener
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
        each_accepted { |io, address| @server.accepted(io, address) }
      end

      # @rbs return: void
      def each_accepted
        while true
          begin
            io = @socket.accept
          rescue Errno::EMFILE, Errno::ENFILE, Errno::ENOBUFS, Errno::ENOMEM
            @server.counters.count("refused.accept")
            sleep(0.05)
            next
          rescue Errno::ECONNABORTED, Errno::ECONNRESET
            next
          rescue IOError, SystemCallError
            break if @socket.closed?
            raise
          end
          begin
            size = @server.config.send_buffer_size
            io.setsockopt(Socket::SOL_SOCKET, Socket::SO_SNDBUF, size) if size > 0
            address = nil
            unless @unix
              io.setsockopt(Socket::IPPROTO_TCP, Socket::TCP_NODELAY, 1)
              address = Listener.peer_address(io.remote_address.ip_address)
            end
            yield io, address
          rescue IOError, SystemCallError
            io.close unless io.closed?
          end
        end
      end
    end
  end
end
