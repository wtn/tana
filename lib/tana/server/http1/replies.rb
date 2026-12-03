require "tana/server/metrics"

module Tana
  class Server
    module HTTP1
      module Replies
        EMPTY = "".freeze
        GET = "GET".freeze
        HEAD = "HEAD".freeze
        HEALTHY = "ok\n".freeze
        UNHEALTHY = "unavailable\n".freeze
        LIMIT_BODY = "LIMIT-BODY".freeze
        LIMIT_BODY_BUFFER = "LIMIT-BODY-BUFFER".freeze
        LIMIT_BODY_SPOOL = "LIMIT-BODY-SPOOL".freeze
        HEALTH = "health".freeze
        APP_CONTEXT = "app".freeze
        PROXY_CONTEXT = "proxy field".freeze
        STREAM_CANCELLED = "STREAM-CANCELLED".freeze
        TIMEOUT_WRITE = "TIMEOUT-WRITE".freeze
        TIMEOUT_BODY = "TIMEOUT-BODY".freeze
        REQUEST_CHARSET = "REQUEST-CHARSET".freeze
        WEBSOCKET_VERSION = "WEBSOCKET-VERSION".freeze

        private

        #: (String, Integer) -> void
        def reject_head(rule, size)
          @head_request = @buffer.start_with?("HEAD ".freeze) if size == 0
          @server.counters.count("rejected.input", @id)
          write_simple(rule == "HTTP1-EXPECT" ? 417 : 400, rule, EMPTY)
        end

        #: (Fields) -> bool
        def metrics?(fields)
          Metrics.enabled?(@server.config, @peer_address, @tls_verified, fields, @proxy_protocol)
        end

        #: (Fields, Tana::HTTP1::Request) -> bool
        def answer_metrics(fields, parser)
          as_json = Metrics.json?(fields)
          body = Metrics.body(@server.stats, @server.counters.events_snapshot, @server.counters.histograms, @server.config, as_json)
          content_type = as_json ? Metrics::JSON_CONTENT_TYPE : Metrics::PROMETHEUS_CONTENT_TYPE
          keep = parser.content_length == 0 && parser.keep_alive? && !closing? && !@server.stopping?
          conn = keep ? (parser.version == Tana::HTTP1::Request::HTTP_1_0 ? Transport::CONN_KEEP_ALIVE : EMPTY) : Transport::CONN_CLOSE
          out = "HTTP/1.1 200 OK\r\ndate: #{@server.date}\r\n" \
                "content-type: #{content_type}\r\ncontent-length: #{body.bytesize}\r\n#{conn}\r\n"
          out << body unless @head_request
          write_raw(out)
          keep
        end

        #: (Fields) -> bool
        def health?(fields)
          path = @server.config.health_path
          return false if path.nil? || !fields.value_equal?(HTTP2::FieldName::PATH, path)

          fields.value_equal?(HTTP2::FieldName::METHOD, GET) || fields.value_equal?(HTTP2::FieldName::METHOD, HEAD)
        end

        #: (Tana::HTTP1::Request) -> bool
        def answer_health(parser)
          healthy = @server.healthy?
          @server.counters.count(HEALTH)
          body = healthy ? HEALTHY : UNHEALTHY
          keep = parser.content_length == 0 && parser.keep_alive? && !closing? && !@server.stopping?
          status = healthy ? 200 : 503
          conn = keep ? (parser.version == Tana::HTTP1::Request::HTTP_1_0 ? Transport::CONN_KEEP_ALIVE : EMPTY) : Transport::CONN_CLOSE
          out = "HTTP/1.1 #{status} #{Transport.reason(status)}\r\ndate: #{@server.date}\r\n" \
                "content-type: text/plain\r\ncontent-length: #{body.bytesize}\r\n#{conn}\r\n"
          out << body unless @head_request
          write_raw(out)
          keep
        end

        #: (Integer, String, String) -> void
        def write_simple(status, body, extra_lines)
          out = "HTTP/1.1 #{status} #{Transport.reason(status)}\r\ndate: #{@server.date}\r\n" \
                "content-type: text/plain\r\ncontent-length: #{body.bytesize}\r\n#{Transport::CONN_CLOSE}#{extra_lines}\r\n"
          out << body unless @head_request
          @refused = true
          write_raw(out)
        rescue Error, IOError, SystemCallError
          nil
        end

        #: (Error) -> void
        def handle_pre_dispatch_error(error)
          rule = error.rule
          if rule == LIMIT_BODY
            @server.counters.count("limit.body", @id)
            write_simple(413, LIMIT_BODY, EMPTY)
          elsif rule == LIMIT_BODY_BUFFER
            @server.counters.count("limit.body_buffer", @id)
            write_simple(503, EMPTY, EMPTY)
          elsif rule == LIMIT_BODY_SPOOL
            @server.counters.count("limit.body_spool", @id)
            write_simple(503, EMPTY, EMPTY)
          elsif rule == TIMEOUT_BODY
            @server.counters.count("timeout.body", @id)
            write_simple(408, EMPTY, EMPTY)
          else
            @server.counters.count("rejected.input", @id)
            write_simple(400, rule, EMPTY)
          end
        end

        #: (Transport, Response, Error) -> Response
        def answer_error(transport, response, error)
          rule = error.rule
          return response if rule == STREAM_CANCELLED || rule == TIMEOUT_WRITE

          if rule.start_with?("FORWARDED-") || rule.start_with?("XFF-")
            @server.error(error, PROXY_CONTEXT)
            fail_response(transport, response, 400, EMPTY)
          elsif rule == LIMIT_BODY
            @server.counters.count("limit.body", @id)
            fail_response(transport, response, 413, LIMIT_BODY)
          elsif rule == TIMEOUT_BODY
            @server.counters.count("timeout.body", @id)
            fail_response(transport, response, 408, EMPTY)
          elsif input_rule?(rule)
            @server.counters.count("rejected.input", @id)
            status = rule == REQUEST_CHARSET ? 415 : 400
            fail_response(transport, response, status, rule)
          else
            @server.error(error, APP_CONTEXT)
            fail_response(transport, response, 500, EMPTY)
          end
        end

        #: (String) -> bool
        def input_rule?(rule)
          rule.start_with?("QUERY-") || rule.start_with?("MULTIPART-") || rule.start_with?("CONTENT-TYPE-") ||
            rule.start_with?("CONTENT-DISPOSITION-") || rule.start_with?("ACCEPT-") || rule.start_with?("RANGE-") ||
            rule.start_with?("REQUEST-") || rule == WEBSOCKET_VERSION || rule == "WEBSOCKET-PROTOCOL" ||
            rule == "WEBSOCKET-EXTENSIONS" || rule.start_with?("HTTP1-")
        end

        #: (Transport, Response, Integer, String) -> Response
        def fail_response(transport, response, status, body)
          if response.head_sent?
            transport.reset(HTTP2::Frame::INTERNAL_ERROR)
            return response
          end

          transport.disable_keep_alive if status >= 500 || status == 408 || status == 413
          answer = Response.new(transport, @head_request)
          answer["content-type"] = "text/plain"
          if body == WEBSOCKET_VERSION && transport.websocket?
            status = 426
            answer["sec-websocket-version"] = WebSocket::VERSION
          end
          answer.status = status
          answer.deliver(body)
          answer
        rescue Error
          response
        end
      end
    end
  end
end
