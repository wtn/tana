require "socket"

module Tana
  class Server
    # Systemd socket activation (LISTEN_PID / LISTEN_FDS, SD_LISTEN_FDS_START=3)
    # and opt-in SO_REUSEPORT TCP socket binding.
    module SocketActivation
      SD_LISTEN_FDS_START = 3

      # Returns the list of inherited listening file descriptors when
      # LISTEN_PID matches the current process and LISTEN_FDS > 0.
      #: (?Hash[String, String]) -> Array[Integer]
      def self.fds(env = ENV.to_h)
        return [] unless env["LISTEN_PID"] == Process.pid.to_s

        count = env["LISTEN_FDS"].to_i
        return [] if count <= 0

        list = []
        i = 0
        while i < count
          list << (SD_LISTEN_FDS_START + i)
          i += 1
        end
        list
      end

      # True when fd refers to a bound UNIX domain listening socket.
      #: (Integer) -> bool
      def self.unix_fd?(fd)
        probe = Socket.for_fd(fd)
        probe.autoclose = false
        probe.local_address.unix?
      end

      # Wraps an already-listening UNIX socket file descriptor.
      #: (Integer) -> UNIXServer
      def self.wrap_unix(fd)
        socket = UNIXServer.for_fd(fd)
        socket.close_on_exec = true if socket.respond_to?(:close_on_exec=)
        socket
      end

      # Wraps an already-listening TCP socket file descriptor.
      #: (Integer) -> TCPServer
      def self.wrap_tcp(fd)
        socket = TCPServer.for_fd(fd)
        socket.close_on_exec = true if socket.respond_to?(:close_on_exec=)
        socket
      end

      # Wraps an already-listening file descriptor as a UNIXServer or
      # TCPServer without unlinking its path on stop.
      def self.wrap(fd)
        unix_fd?(fd) ? wrap_unix(fd) : wrap_tcp(fd)
      end

      # Binds a TCPServer on host:port. When reuse_port is true and the
      # OS supports SO_REUSEPORT, sets SO_REUSEPORT before bind.
      #: (String, Integer, ?reuse_port: bool) -> TCPServer
      def self.bind_tcp(host, port, reuse_port: false)
        return TCPServer.new(host, port) unless reuse_port

        sockaddr = Socket.pack_sockaddr_in(port, host)
        resolved = Socket.unpack_sockaddr_in(sockaddr)[1]
        family = resolved.include?(":") ? Socket::AF_INET6 : Socket::AF_INET
        raw = Socket.new(family, Socket::SOCK_STREAM)
        begin
          raw.setsockopt(Socket::SOL_SOCKET, Socket::SO_REUSEADDR, 1)
          if defined?(Socket::SO_REUSEPORT)
            raw.setsockopt(Socket::SOL_SOCKET, Socket::SO_REUSEPORT, 1)
          end
          raw.bind(sockaddr)
          raw.listen(Socket::SOMAXCONN)
          fd = raw.fileno
          raw.autoclose = false
          TCPServer.for_fd(fd)
        rescue StandardError
          raw.close unless raw.closed?
          raise
        end
      end

      # Adds a TCP listener with optional SO_REUSEPORT to a threaded Server.
      def self.listen_tcp(server, host, port, reuse_port: false)
        socket = bind_tcp(host, port, reuse_port: reuse_port)
        server.add_listener(Server::Listener.new(server, socket, false))
        socket.local_address.ip_port
      end

      # Adds a TLS listener with optional SO_REUSEPORT to a threaded Server.
      def self.listen_tls(server, host, port, context, proxy_protocol: false, reuse_port: false)
        require "tana/server/tls"
        socket = bind_tcp(host, port, reuse_port: reuse_port)
        server.add_listener(Server::TLS::Listener.new(server, socket, context, proxy_protocol: proxy_protocol))
        socket.local_address.ip_port
      end

      # Adds an inherited listening FD (TCP or UNIX) to a threaded Server.
      def self.listen_fd(server, fd, unlink: false)
        if unix_fd?(fd)
          server.add_listener(Server::Listener.new(server, wrap_unix(fd), true, unlink))
          0
        else
          socket = wrap_tcp(fd)
          server.add_listener(Server::Listener.new(server, socket, false, false))
          socket.local_address.ip_port
        end
      end

      # Adds an inherited TCP listening FD with TLS to a threaded Server.
      def self.listen_tls_fd(server, fd, context, proxy_protocol: false)
        require "tana/server/tls"
        socket = wrap_tcp(fd)
        server.add_listener(Server::TLS::Listener.new(server, socket, context, proxy_protocol: proxy_protocol))
        socket.local_address.ip_port
      end
    end

    # Convenience methods on Server when socket_activation is loaded.
    def listen_fd(fd, unlink: false)
      SocketActivation.listen_fd(self, fd, unlink: unlink)
    end

    def listen_tcp_reuse_port(host, port)
      SocketActivation.listen_tcp(self, host, port, reuse_port: true)
    end
  end
end
