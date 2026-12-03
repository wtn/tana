require "tana/body"
require "tana/error"
require "tana/fields"
require "tana/http1/upgrade_request"
require "tana/http1/websocket"
require "tana/http2/frame"
require "tana/http2/request_fields"
require "tana/request"
require "tana/response"
require "tana/server"
require "tana/server/write_budget"
require "tana/transport"
require "tana/websocket/connection"

module Tana
  class Server
    # WebSockets over HTTP/1.1 (RFC 6455) on the listeners of the
    # server, for a proxy that does not relay a WebSocket to an HTTP/2
    # upstream (nginx, Caddy). A connection that does not start with the
    # HTTP/2 preface carries one request, GET with Upgrade: websocket,
    # and then the frames of the WebSocket. The app gets the
    # request in the form of an extended CONNECT request and accepts it
    # with Tana::Response#accept_websocket, as over HTTP/2.
    module Upgrade
      # Makes the listeners of the server take a WebSocket over HTTP/1.1:
      # a connection whose first bytes are not the HTTP/2 preface comes
      # here. Call it before Server#start.
      #: (Server) -> void
      def self.enable(server)
        server.http1_handler = Handler.new(server)
      end

      # The value of Sec-WebSocket-Accept for a Sec-WebSocket-Key
      # (RFC 6455 section 4.2.2).
      #: (String) -> String
      def self.accept_value(key)
        Tana::HTTP1.accept_value(key)
      end

      # The HTTP/1.1 handler of a server (Server#http1_handler): starts
      # a Connection for each socket, on a thread of its own, as a
      # tunnel over HTTP/2 has, counted against Config#max_tunnels.
      class Handler
        #: (Server) -> void
        def initialize(server)
          @server = server
          @mutex = Mutex.new
          @connections = {}
        end

        # io is the socket of a connection that began with bytes, which
        # are not the HTTP/2 preface. The signature is left to inference.
        # @rbs return: void
        def call(io, peer_address, scheme, bytes, tls_verified = false, proxy_protocol = false)
          connection = Connection.new(@server, self, io, peer_address, scheme, bytes, tls_verified, proxy_protocol)
          @mutex.synchronize { @connections[connection.id] = connection }
          connection.start
        rescue ThreadError
          ended(connection)
          @server.counters.count("refused.accept")
          @server.connection_finished(peer_address)
          io.close
        end

        # Sends a Close frame with 1001 on each open WebSocket, and waits
        # up to a second, or to deadline (a monotonic time) when sooner,
        # for the connections to end.
        #: (Float) -> void
        def stop(deadline)
          connections = @mutex.synchronize { @connections.values }
          connections.each { |connection| connection.going_away }
          limit = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 1.0
          deadline = limit if limit < deadline
          connections.each do |connection|
            left = deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
            connection.join(left > 0.0 ? left : 0.0)
            connection.close
          end
        end

        # Called by Connection at its end.
        # @rbs return: void
        def ended(connection)
          @mutex.synchronize { @connections.delete(connection.id) }
        end
      end

      # One connection: reads the request head, calls the app, and ends
      # with the WebSocket.
      class Connection
        READ_SIZE = 16_384

        # The number of the connection in the server.
        attr_reader :id #: Integer

        # io is the socket, and bytes what the Session read of the
        # request. The signature is left to inference.
        # @rbs return: void
        def initialize(server, handler, io, peer_address, scheme, bytes, tls_verified = false, proxy_protocol = false)
          @server = server
          @listener = handler
          @io = io
          @peer_address = peer_address
          @scheme = scheme
          @tls_verified = tls_verified
          @proxy_protocol = proxy_protocol
          @bytes = bytes
          @id = server.next_connection_id
          @chunk = String.new(encoding: Encoding::BINARY)
          @mutex = Mutex.new
          @thread = nil
          @response = nil
          @transport = nil
        end

        #: () -> void
        def start
          @thread = Thread.new { run }
        end

        # Sends a Close frame with 1001 when the WebSocket is open.
        #: () -> void
        def going_away
          response = @mutex.synchronize { @response }
          websocket = response&.websocket
          websocket&.shutdown(WebSocket::GOING_AWAY, "")
          nil
        end

        #: (Float) -> void
        def join(seconds)
          @thread&.join(seconds)
          nil
        end

        #: () -> void
        def close
          transport = @mutex.synchronize { @transport }
          transport&.close
          @io.close
        rescue IOError, SystemCallError
          nil
        end

        private

        #: () -> void
        def run
          Thread.current.name = "tana-tunnel"
          serve
        rescue IOError, SystemCallError
          nil
        rescue StandardError, ScriptError, SystemStackError => e
          @server.error(e, "websocket connection")
        ensure
          close
          @server.connection_finished(@peer_address)
          @listener.ended(self)
        end

        #: () -> void
        def serve
          buffer = @bytes
          size = 0
          parser = Tana::HTTP1::UpgradeRequest.new
          fields = nil
          begin
            size = read_head(buffer)
            return if size == 0

            parser.parse(buffer, size, @scheme)
            fields = Fields.new(parser.block)
            HTTP2::RequestFields.check(fields)
          rescue Error => e
            rule = e.rule
            if rule == "HTTP1-METHOD" || rule == "HTTP1-UPGRADE" || rule == "HTTP1-VERSION" || rule == "HTTP1-BODY"
              # A plain HTTP/1.x request: the proxy has to speak HTTP/2.
              note = "A WebSocket upgrade (GET with Upgrade: websocket) is taken over HTTP/1.1. This request was refused by the rule #{rule}.\n"
              @server.http2_required(@io, note, buffer.start_with?("HEAD ".freeze))
            else
              @server.counters.count("rejected.input")
              refuse(400, rule, "")
            end
            return
          end
          key = @server.body_budget.address(@peer_address, fields, @tls_verified, @proxy_protocol)
          unless @server.tunnel_started(key)
            @server.counters.count("refused.tunnel")
            retry_after = @server.config.tunnel_retry_after
            refuse(503, "", retry_after > 0 ? "retry-after: #{retry_after}\r\n" : "")
            return
          end
          begin
            transport = Transport.new(@io, @server, parser.key, buffer.byteslice(size, buffer.bytesize - size))
            @mutex.synchronize { @transport = transport }
            call_app(transport, fields)
          ensure
            @server.tunnel_finished(key)
          end
        end

        # Reads up to the empty line of the head, within
        # Config#preface_timeout seconds. 0 for a connection that
        # closed or sent no head in time.
        #: (String) -> Integer
        def read_head(buffer)
          deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + @server.config.preface_timeout
          scanned = 0
          while true
            size = Tana::HTTP1::UpgradeRequest.size(buffer, scanned)
            scanned = buffer.bytesize
            return size if size > 0

            # A TLS socket can hold bytes that the TCP socket does not show.
            chunk = @io.read_nonblock(READ_SIZE, @chunk, exception: false)
            return 0 if chunk.nil?

            unless chunk == :wait_readable
              buffer.append_as_bytes(@chunk)
              next
            end
            left = deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
            unless left > 0.0 && @io.wait_readable(left)
              @server.counters.count("timeout.preface")
              return 0
            end
          end
        end

        # transport is the Transport of the connection.
        # @rbs return: void
        def call_app(transport, fields)
          config = @server.config
          request = Request.new(fields, Body.new(transport, -1))
          response = Response.new(transport, false)
          @mutex.synchronize { @response = response }
          @server.counters.request_started
          begin
            request.local_port = @local_port ||= Server.local_port(@io.to_io.local_address)
            @server.apply_proxy(request, @peer_address, fields, @scheme, @tls_verified, @proxy_protocol)
            response.websocket_timeouts(config.tunnel_idle_timeout, config.tunnel_pong_timeout, config.tunnel_close_timeout)
            response.websocket_max_pending_bytes = config.tunnel_max_pending_bytes
            budget = @server.body_budget
            response.websocket_input = InputLimit.new(config, budget, budget.address(@peer_address, fields, @tls_verified, @proxy_protocol))
            @server.app.call(request, response)
            response.finish unless response.finished?
            websocket = response.websocket
            unless websocket.nil?
              websocket.close
              @server.counters.count("timeout.tunnel") if websocket.error == WebSocket::Connection::TIMEOUT
              @server.counters.count("tunnel.slow") if websocket.error == WebSocket::Connection::SLOW
            end
          rescue Error => e
            response = answer(transport, response, e)
          rescue SystemExit, SignalException
            raise
          rescue Exception => e
            @server.error(e, "app")
            response = fail_response(transport, response, 500, "")
          ensure
            response.websocket_input&.release
            begin
              request.close
            rescue StandardError => error
              @server.error(error, "request.close")
            end
            @server.finished(@id, transport.stream_id, transport.started_at, transport.reset_code, request, response)
          end
        end

        # An error of Tana from the app: a 400 with the rule for input
        # that a parser refused, and a 500 otherwise.
        #: (Transport, Response, Error) -> Response
        def answer(transport, response, error)
          rule = error.rule
          return response if rule == "STREAM-CANCELLED" || rule == "TIMEOUT-WRITE"

          if rule.start_with?("FORWARDED-") || rule.start_with?("XFF-")
            @server.error(error, "proxy field")
            fail_response(transport, response, 400, "")
          elsif rule.start_with?("WEBSOCKET-") || rule.start_with?("QUERY-") || rule == "REQUEST-CHARSET"
            @server.counters.count("rejected.input")
            fail_response(transport, response, 400, rule)
          else
            @server.error(error, "app")
            fail_response(transport, response, 500, "")
          end
        end

        #: (Transport, Response, Integer, String) -> Response
        def fail_response(transport, response, status, body)
          if response.head_sent?
            transport.reset(HTTP2::Frame::INTERNAL_ERROR)
            return response
          end

          answer = Response.new(transport, false)
          answer["content-type"] = "text/plain"
          if body == "WEBSOCKET-VERSION"
            status = 426
            answer["sec-websocket-version"] = WebSocket::VERSION
          end
          answer.status = status
          answer.deliver(body)
          answer
        rescue Error
          response
        end

        # An answer before the app is called.
        #: (Integer, String, String) -> void
        def refuse(status, body, lines)
          @io.write(
            "HTTP/1.1 #{status} #{Transport.reason(status)}\r\ndate: #{@server.date}\r\ncontent-type: text/plain\r\n" \
            "content-length: #{body.bytesize}\r\nconnection: close\r\n#{lines}\r\n#{@bytes.start_with?("HEAD ".freeze) ? "" : body}",
          )
          Server.linger(@io, @server.config.linger_timeout)
          nil
        rescue IOError, SystemCallError
          nil
        end
      end

      # The transport of the one request of a connection: what
      # Tana::Response and Tana::WebSocket::Connection call, over the
      # socket.
      class Transport < Tana::Transport
        include WriteBudget

        CONTENT_LENGTH = "content-length".freeze
        NO_LIMIT = 86_400.0
        WAKE = "w".freeze

        # 1: the access log has a stream id for each request.
        attr_reader :stream_id #: Integer
        attr_reader :started_at #: Float

        #: (Integer) -> String
        def self.reason(status)
          case status
          when 101 then "Switching Protocols"
          when 200 then "OK"
          when 400 then "Bad Request"
          when 401 then "Unauthorized"
          when 403 then "Forbidden"
          when 404 then "Not Found"
          when 405 then "Method Not Allowed"
          when 426 then "Upgrade Required"
          when 500 then "Internal Server Error"
          when 501 then "Not Implemented"
          when 503 then "Service Unavailable"
          else "Status"
          end
        end

        # io is the socket, key the Sec-WebSocket-Key of the request,
        # and pending the bytes that arrived after the request head. The
        # signature is left to inference.
        # @rbs return: void
        def initialize(io, server, key, pending)
          @io = io
          @server = server
          @key = key
          @pending = String.new(pending, encoding: Encoding::BINARY)
          @chunk = String.new(encoding: Encoding::BINARY)
          @eof = false
          @stream_id = 1
          @started_at = Process.clock_gettime(Process::CLOCK_MONOTONIC)
          @mutex = Mutex.new
          @write_wait = 0.0
          @reset_code = -1
          @upgraded = false
          @closed = false
          @wants_write = false
          @write_needs_read = false
          @wake_reader, @wake_writer = IO.pipe
        end

        # The code of a reset, or -1.
        #: () -> Integer
        def reset_code
          @mutex.synchronize { @reset_code }
        end

        #: () -> bool
        def cancelled?
          @mutex.synchronize { @closed || @reset_code >= 0 }
        end

        #: () -> bool
        def draining?
          @server.stopping?
        end

        #: () -> Fields?
        def trailers
          nil
        end

        # The next bytes of the client, or nil at the end.
        #: () -> String?
        def read
          while @pending.empty?
            return nil if @eof

            wait(NO_LIMIT)
          end
          chunk = @pending
          @pending = String.new(encoding: Encoding::BINARY)
          chunk
        end

        # Waits up to seconds: 1 for bytes of the client or the end, 2
        # for a wake or for a socket that takes bytes again after
        # send_some found it full, 0 after the time.
        #: (Float) -> Integer
        def wait(seconds)
          return 1 if !@pending.empty? || @eof

          # A read first: a TLS socket can hold bytes that the TCP socket
          # under it does not show.
          return 1 if !@write_needs_read && fill

          writers = @wants_write ? [@io] : []
          ready = IO.select([@io, @wake_reader], writers, nil, seconds)
          return 0 if ready.nil?

          if ready[0].include?(@wake_reader)
            @wake_reader.read_nonblock(64, exception: false)
            return 2
          end
          if @write_needs_read
            @write_needs_read = false
            return 2
          end
          unless ready[1].empty?
            @wants_write = false
            return 2
          end
          fill
          1
        rescue IOError, SystemCallError
          @eof = true
          1
        end

        # Makes the current or the next wait return 2.
        #: () -> void
        def wake
          @wake_writer.write_nonblock(WAKE, exception: false)
          nil
        rescue IOError, SystemCallError
          nil
        end

        #: (Fields) -> void
        def send_websocket(fields)
          @upgraded = true
          write(head(101, fields, "upgrade: websocket\r\nconnection: Upgrade\r\nsec-websocket-accept: #{Upgrade.accept_value(@key)}\r\n"))
        end

        #: (Integer, Fields, bool) -> void
        def send_head(status, fields, end_stream)
          if status < 200
            write(head(status, fields, ""))
          else
            length = end_stream && fields[CONTENT_LENGTH].nil? ? "content-length: 0\r\n" : ""
            write(head(status, fields, "connection: close\r\n#{length}"))
          end
        end

        #: (String, bool) -> void
        def send_data(bytes, end_stream)
          write(bytes) unless bytes.empty?
          finish if end_stream
        end

        # Writes the bytes from offset that the socket takes now, and
        # returns the count.
        #: (String, Integer) -> Integer
        def send_some(bytes, offset)
          raise Error.new("STREAM-CANCELLED", "the connection is closed") if cancelled?

          piece = offset == 0 ? bytes : bytes.byteslice(offset, bytes.bytesize - offset)
          written = @io.write_nonblock(piece, exception: false)
          if written == :wait_writable || written == :wait_readable
            @write_needs_read = written == :wait_readable
            @wants_write = written == :wait_writable
            return 0
          end
          @write_needs_read = false
          @wants_write = false

          count = 0
          count += written
          count
        rescue IOError, SystemCallError
          raise Error.new("STREAM-CANCELLED", "the connection is closed")
        end

        #: (Integer, Fields, String) -> void
        def send_response(status, fields, body)
          length = fields[CONTENT_LENGTH].nil? ? "content-length: #{body.bytesize}\r\n" : ""
          upgrade = status == 426 ? "upgrade: websocket\r\n" : ""
          write(head(status, fields, "connection: close\r\n#{upgrade}#{length}") + body)
          finish
        end

        # HTTP/1.1 with no chunked coding has no trailer section.
        #: (Fields) -> void
        def send_trailers(fields)
          finish
        end

        #: (Integer) -> void
        def reset(code)
          @mutex.synchronize { @reset_code = code }
          close
        end

        #: () -> void
        def close
          already = @mutex.synchronize do
            if @closed
              true
            else
              @closed = true
              false
            end
          end
          return if already

          begin
            @io.close
          rescue IOError, SystemCallError
            nil
          end
          @wake_reader.close
          @wake_writer.close
          nil
        rescue IOError, SystemCallError
          nil
        end

        private

        # Reads what the socket has into @pending. True for bytes or the
        # end of the connection.
        #: () -> bool
        def fill
          result = @io.read_nonblock(Upgrade::Connection::READ_SIZE, @chunk, exception: false)
          if result.nil?
            @eof = true
            return true
          end
          return false if result == :wait_readable

          @pending.append_as_bytes(@chunk)
          true
        rescue IOError, SystemCallError
          @eof = true
          true
        end

        #: (Integer, Fields, String) -> String
        def head(status, fields, lines)
          out = String.new(encoding: Encoding::BINARY)
          out << "HTTP/1.1 " << status.to_s << " " << Transport.reason(status) << "\r\n"
          out << "date: " << @server.date << "\r\n" if status >= 200 || status == 101
          out << lines
          i = 0
          while i < fields.count
            out << fields.name(i) << ": " << fields.value(i) << "\r\n"
            i += 1
          end
          out << "\r\n"
          out
        end

        #: (String) -> void
        def write(bytes)
          check_write_cancelled
          timeout = @server.config.write_timeout
          return if write_to_socket(bytes, timeout)

          @server.counters.count("timeout.write")
          close
          raise Error.new("TIMEOUT-WRITE", "write timed out after #{timeout} seconds")
        rescue IOError, SystemCallError
          raise Error.new("STREAM-CANCELLED", "the connection is closed")
        end

        def check_write_cancelled
          raise Error.new("STREAM-CANCELLED", "the connection is closed") if cancelled?
        end

        # The end of the sending side.
        #: () -> void
        def finish
          @io.close_write unless @mutex.synchronize { @closed }
          nil
        rescue IOError, SystemCallError
          nil
        end
      end
    end
  end
end
