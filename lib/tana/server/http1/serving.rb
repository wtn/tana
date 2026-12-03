module Tana
  class Server
    module HTTP1
      module Serving
        include Replies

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
            @server.apply_proxy(request, @peer_address, fields, @scheme, @tls_verified)
            if transport.websocket?
              response.websocket_timeouts(config.tunnel_idle_timeout, config.tunnel_pong_timeout, config.tunnel_close_timeout)
              response.websocket_max_pending_bytes = config.tunnel_max_pending_bytes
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
          rescue StandardError, ScriptError, SystemStackError => e
            @server.error(e, APP_CONTEXT)
            response = fail_response(transport, response, 500, EMPTY)
          end
        ensure
          close_files(request) if request
          @server.counters.count("cookie.skipped") if request && request.cookies_skipped > 0
          @server.finished(@id, transport.stream_id, transport.started_at, transport.reset_code, request, response, queue_seconds) if request && response
          track_response(nil) if transport.websocket?
        end

        #: (Request) -> void
        def close_files(request)
          request.close
        rescue StandardError, ScriptError, SystemStackError => e
          @server.error(e, FILES_CONTEXT)
        end

        # Serves one request. Returns true when keep-alive should continue.
        #: () -> bool
        def serve_one
          @head_request = false
          head_limit = @server.config.max_header_list_size
          head_limit = Tana::HTTP1::Request::MAX_LENGTH if head_limit < Tana::HTTP1::Request::MAX_LENGTH
          size = 0
          parser = @parser
          fields = nil
          begin
            size = read_head(head_limit)
            return false if size == 0

            @head_request = @buffer.start_with?("HEAD ".freeze)
            parser.parse(@buffer, size, @scheme, head_limit)
            if size == @buffer.bytesize
              @buffer.clear
            else
              @buffer.bytesplice(0, size, EMPTY)
            end
            fields = Fields.new(parser.block)
            HTTP2::RequestFields.check(fields, @server.config.health_path || EMPTY)
          rescue Error => e
            reject_head(e.rule, size)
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
          end

          dispatch(transport)

          transport.keep_alive? && !closing? && !@server.stopping?
        end

        #: (Fields, Tana::HTTP1::Request, Integer) -> void
        def serve_websocket(fields, parser, stream_id)
          unless @server.tunnel_started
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
            @server.tunnel_finished
          end
        end

        #: (Integer) -> Integer
        def read_head(max_length)
          scanned = 0
          deadline = -1.0
          idle = @request_count > 0 && @buffer.empty?
          while true
            size = Tana::HTTP1::Request.size(@buffer, max_length, scanned)
            return size if size > 0

            scanned = @buffer.bytesize
            chunk = @io.read_nonblock(READ_SIZE, @chunk, exception: false)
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
