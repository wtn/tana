module Tana
  class Server
    module HTTP1
      module Serving
        include Replies

        attr_reader :peer_address, :tls_verified, :proxy_protocol

        READ_SIZE = 16_384
        CONTINUE_RESPONSE = "HTTP/1.1 100 Continue\r\n\r\n".freeze
        DISPATCH_TUNNEL = "dispatch.tunnel".freeze
        FILES_CONTEXT = "files sink".freeze

        private

        #: (Transport, Float) -> void
        def call_app(transport, queue_seconds)
          config = @server.config
          fields = transport.fields
          head = fields.value_equal?(HTTP2::FieldName::METHOD, HEAD)
          request = Request.new(fields, Body.new(transport, transport.body_length))
          request.http_version = transport.version
          response = Response.new(transport, head)
          track_response(response) if transport.websocket?
          return if transport.cancelled?

          begin
            request.local_port = @local_port ||= Server.local_port(@io.to_io.local_address)
            @server.apply_proxy(request, @peer_address, fields, @scheme, @tls_verified, @proxy_protocol)
            if transport.websocket?
              response.websocket_timeouts(config.tunnel_idle_timeout, config.tunnel_pong_timeout, config.tunnel_close_timeout)
              response.websocket_max_pending_bytes = config.tunnel_max_pending_bytes
              budget = @server.body_budget
              response.websocket_input = InputLimit.new(config, budget, budget.address(@peer_address, fields, @tls_verified, @proxy_protocol))
            end
            @server.app.call(request, response)
            response.finish unless response.finished?
            websocket = response.websocket
            unless websocket.nil?
              websocket.close
              @server.counters.count("timeout.tunnel") if websocket.error == WebSocket::Connection::TIMEOUT
              @server.counters.count("tunnel.slow") if websocket.error == WebSocket::Connection::SLOW
            end
          rescue Error => e
            response = answer_error(transport, response, e)
          rescue SystemExit, SignalException
            raise
          rescue Exception => e
            @server.error(e, APP_CONTEXT)
            response = fail_response(transport, response, 500, EMPTY)
          end
        ensure
          close_files(request) if request
          response&.websocket_input&.release
          @server.counters.count("cookie.skipped") if request && request.cookies_skipped > 0
          @finished_request = request
          @finished_response = response
          @finished_queue = queue_seconds
          finished(transport) unless transport.deferred?
          track_response(nil) if transport.websocket?
        end

        # Counts and logs the last request, once its response was sent.
        #: (Transport) -> void
        def finished(transport)
          request = @finished_request
          response = @finished_response
          @finished_request = nil
          @finished_response = nil
          return if request.nil? || response.nil?

          @server.finished(@id, transport.stream_id, transport.started_at, transport.reset_code, request, response, @finished_queue)
        end

        #: (Request) -> void
        def close_files(request)
          request.close
        rescue StandardError, ScriptError, SystemStackError => e
          @server.error(e, FILES_CONTEXT)
        end

        # Before the close of a connection on which request bytes may still
        # arrive: after a refusal, and after a body that was not read.
        #: () -> void
        def linger
          return unless @refused || (@request_count > 0 && @transport.unread_body?)

          Server.linger(@io, @server.config.linger_timeout)
        end

        # Serves one request. Returns true when keep-alive should continue.
        #: () -> bool
        def serve_one
          @head_request = false
          head_limit = @server.config.max_header_list_size
          head_limit = Tana::HTTP1::Request::MAX_LENGTH if head_limit < Tana::HTTP1::Request::MAX_LENGTH
          size = 0
          fields = nil
          begin
            size = read_head(head_limit)
            return false if size == 0

            @head_request = @buffer.start_with?("HEAD ".freeze)
            parser = request_parser
            fields = parser.parse_fields(@buffer, size, @scheme, head_limit, @server.config.health_path || EMPTY)
            if size == @buffer.bytesize
              @buffer.clear
            else
              @buffer.bytesplice(0, size, EMPTY)
            end
          rescue Error => e
            reject_head(e.rule, size)
            return false
          end

          protocol = @server.config.protocol
          if protocol == :h2 || (protocol == :h1_websocket && !parser.websocket?)
            @server.counters.count("refused.http1")
            write_simple(426, Server::HTTP2_REQUIRED, "upgrade: HTTP/2.0\r\n")
            return false
          end

          @request_count += 1
          stream_id = (@request_count * 2) - 1

          if !parser.websocket? && parser.content_length > @server.config.max_body_size
            @server.counters.count("limit.body", @id)
            write_simple(413, LIMIT_BODY, EMPTY)
            return false
          end

          return answer_health(parser) if !parser.websocket? && health?(fields)
          return answer_metrics(fields, parser) if !parser.websocket? && metrics?(fields)

          if parser.websocket?
            serve_websocket(fields, parser, stream_id)
            return false
          end

          if parser.expect_continue? && (parser.chunked? || parser.content_length > 0)
            write_raw(CONTINUE_RESPONSE)
          end

          transport = @transport
          transport.prepare(fields, parser, stream_id)

          begin
            return false unless transport.buffer_initial_body
          rescue Error => e
            handle_pre_dispatch_error(e)
            return false
          else
            dispatch(transport)
          ensure
            transport.release_body
          end

          transport.keep_alive? && !closing? && !@server.stopping?
        end

        #: (Fields, Tana::HTTP1::Request, Integer) -> void
        def serve_websocket(fields, parser, stream_id)
          key = @server.body_budget.address(@peer_address, fields, @tls_verified, @proxy_protocol)
          unless @server.tunnel_started(key)
            @server.counters.count("refused.tunnel")
            retry_after = @server.config.tunnel_retry_after
            extra = retry_after > 0 ? "retry-after: #{retry_after}\r\n" : EMPTY
            write_simple(503, EMPTY, extra)
            return
          end

          begin
            @server.counters.count(DISPATCH_TUNNEL)
            @server.counters.request_started(nil, @id)
            transport = @transport
            transport.prepare(fields, parser, stream_id)
            execute(transport)
          ensure
            @server.tunnel_finished(key)
          end
        end

        #: (Integer) -> Integer
        def read_head(max_length)
          scanned = 0
          deadline = -1.0
          idle = @request_count > 0 && @buffer.empty?
          # After a response the next request has not arrived yet, so a
          # plain socket waits before its first read. A TLS socket may
          # hold bytes that the TCP socket no longer reports.
          wait_first = idle && @plain
          while true
            size = Tana::HTTP1::Request.size(@buffer, max_length, scanned)
            return size if size > 0

            scanned = @buffer.bytesize
            chunk = wait_first ? :wait_readable : @io.read_nonblock(READ_SIZE, @chunk, exception: false)
            wait_first = false
            return 0 if chunk.nil?

            unless chunk == :wait_readable
              @buffer.append_as_bytes(@chunk)
              if idle
                idle = false
                deadline = -1.0
              end
              next
            end

            deadline = now + (idle ? @server.config.idle_timeout : @server.config.preface_timeout) if deadline < 0.0
            left = deadline - now
            if left <= 0.0
              @server.counters.count(idle ? "timeout.idle" : "timeout.preface")
              return 0
            end
            return 0 if idle && (closing? || @server.stopping?)

            wait_for_head(left < 1.0 ? left : 1.0, idle)
          end
        end
      end
    end
  end
end
