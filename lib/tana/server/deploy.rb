require "fileutils"
require "socket"

module Tana
  class Server
    # Deployment helpers: PID file management and an HTTP-to-HTTPS
    # 308 Permanent Redirect listener for direct TLS deployments.
    module Deploy
      def self.write_pidfile(path)
        dir = File.dirname(path)
        FileUtils.mkdir_p(dir) unless dir == "." || Dir.exist?(dir)
        File.write(path, "#{Process.pid}\n")
      end

      def self.remove_pidfile(path)
        return unless path && File.exist?(path)
        return unless File.read(path).strip == Process.pid.to_s

        File.unlink(path)
      rescue SystemCallError
        nil
      end

      # Minimal TCP listener answering HTTP/1.x requests with 308 to https://,
      # bounded in concurrency and enforcing an absolute header read deadline.
      class HTTPRedirect
        MAX_HEAD = 8192
        DEFAULT_MAX_CONNECTIONS = 64
        CRLF = "\r\n".freeze
        HEADER_END = "\r\n\r\n".freeze
        HOST_PREFIX = "host:".freeze
        BAD_REQUEST = "HTTP/1.1 400 Bad Request\r\ncontent-length: 0\r\nconnection: close\r\n\r\n".freeze
        REQUEST_TIMEOUT = "HTTP/1.1 408 Request Timeout\r\ncontent-length: 0\r\nconnection: close\r\n\r\n".freeze

        attr_reader :socket

        def self.from_fd(fd, https_port: 443, timeout: 5.0, max_connections: DEFAULT_MAX_CONNECTIONS)
          sock = TCPServer.for_fd(fd)
          sock.close_on_exec = true if sock.respond_to?(:close_on_exec=)
          new(nil, 0, https_port: https_port, timeout: timeout, max_connections: max_connections, socket: sock)
        end

        def initialize(host, port, https_port: 443, timeout: 5.0, max_connections: DEFAULT_MAX_CONNECTIONS, socket: nil)
          @host = host
          @port = port
          @https_port = https_port
          @timeout = timeout
          @max_connections = max_connections
          @socket = socket
          @mutex = Mutex.new
          @active = 0
          @thread = nil
          @stopping = false
        end

        def start
          @socket ||= TCPServer.new(@host, @port)
          port = @socket.local_address.ip_port
          @thread = Thread.new { accept_loop }
          port
        end

        def stop
          @stopping = true
          @socket&.close unless @socket&.closed?
          @thread&.join(1.0)
        rescue IOError, SystemCallError
          nil
        end

        private

        def accept_loop
          until @stopping
            begin
              io = @socket.accept
            rescue IOError, SystemCallError
              break if @stopping || @socket.closed?

              next
            end
            admitted = @mutex.synchronize do
              if @active < @max_connections
                @active += 1
                true
              else
                false
              end
            end
            unless admitted
              begin
                io.close unless io.closed?
              rescue IOError, SystemCallError
                nil
              end
              next
            end
            begin
              Thread.new(io) { |client| handle(client) }
            rescue ThreadError
              @mutex.synchronize { @active -= 1 }
              begin
                io.close unless io.closed?
              rescue IOError, SystemCallError
                nil
              end
            end
          end
        end

        def handle(io)
          deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + @timeout
          buf = String.new(encoding: Encoding::BINARY)
          head_end = nil
          while head_end.nil?
            left = deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
            if left <= 0.0
              write_best_effort(io, REQUEST_TIMEOUT)
              return
            end
            chunk = io.read_nonblock(4096, exception: false)
            if chunk.nil?
              return
            elsif chunk == :wait_readable
              ready = io.wait_readable(left)
              unless ready
                write_best_effort(io, REQUEST_TIMEOUT)
                return
              end
              next
            end
            buf << chunk
            if buf.bytesize > MAX_HEAD
              write_best_effort(io, BAD_REQUEST)
              return
            end
            head_end = buf.index(HEADER_END)
          end

          head = buf.byteslice(0, head_end)
          location = build_location(head)
          if location.nil?
            write_best_effort(io, BAD_REQUEST)
          else
            write_best_effort(
              io,
              "HTTP/1.1 308 Permanent Redirect\r\nlocation: #{location}\r\n" \
              "content-length: 0\r\nconnection: close\r\n\r\n",
            )
          end
        rescue EOFError, IOError, SystemCallError
          nil
        ensure
          @mutex.synchronize { @active -= 1 }
          begin
            io.close unless io.closed?
          rescue IOError, SystemCallError
            nil
          end
        end

        def write_best_effort(io, data)
          io.timeout = 1.0 if io.respond_to?(:timeout=)
          io.write(data)
        rescue IOError, SystemCallError
          nil
        end

        def build_location(head)
          first_end = head.index(CRLF)
          line = first_end ? head.byteslice(0, first_end) : head
          sp1 = line.index(" ")
          return nil if sp1.nil?

          sp2 = line.index(" ", sp1 + 1)
          return nil if sp2.nil?

          target = line.byteslice(sp1 + 1, sp2 - sp1 - 1)
          return nil unless valid_target?(target)

          host = extract_host(head, first_end)
          return nil if host.nil?

          clean_host = strip_port(host)
          return nil if clean_host.nil? || clean_host.empty?

          suffix = @https_port == 443 ? "" : ":#{@https_port}"
          "https://#{clean_host}#{suffix}#{target}"
        end

        def valid_target?(target)
          return false if target.empty? || !target.start_with?("/") || target.start_with?("//")

          i = 0
          while i < target.bytesize
            b = target.getbyte(i)
            return false if b <= 0x20 || b >= 0x7f

            i += 1
          end
          true
        end

        def extract_host(head, first_end)
          return nil if first_end.nil?

          pos = first_end + 2
          while pos < head.bytesize
            line_end = head.index(CRLF, pos) || head.bytesize
            line = head.byteslice(pos, line_end - pos)
            if line.bytesize >= 5 && line.byteslice(0, 5).downcase == HOST_PREFIX
              return line.byteslice(5, line.bytesize - 5).strip
            end
            pos = line_end + 2
          end
          nil
        end

        def strip_port(host)
          return nil if host.empty?

          i = 0
          while i < host.bytesize
            b = host.getbyte(i)
            return nil if b <= 0x20 || b >= 0x7f || b == 0x2f || b == 0x40 || b == 0x5c

            i += 1
          end
          if host.start_with?("[")
            close = host.index("]")
            return nil if close.nil?

            return host.byteslice(0, close + 1)
          end
          colon = host.index(":")
          colon ? host.byteslice(0, colon) : host
        end
      end
    end
  end
end
