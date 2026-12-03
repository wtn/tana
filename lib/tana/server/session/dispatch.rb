module Tana
  class Server
    # Request execution, timeouts, engine events, health, and pool
    # dispatch of Tana::Server::Session.
    class Session
      # Called by Transport on a pool thread: calls the app for one
      # request.
      #: (Transport) -> void
      def run(transport)
        fields = transport.fields
        request = Request.new(fields, Body.new(transport, transport.body_length))
        head = fields.value_equal?(HTTP2::FieldName::METHOD, HEAD)
        response = Response.new(transport, head)
        if @config.access_log
          wait = now - transport.queued_at
          transport.queue_seconds = wait > 0.0 ? wait : 0.0
        end
        return if transport.cancelled?

        begin
          @server.apply_proxy(request, @peer_address, fields, @scheme, @tls_verified)
          if transport.tunnel
            response.websocket_timeouts(@config.tunnel_idle_timeout, @config.tunnel_pong_timeout, @config.tunnel_close_timeout)
            response.websocket_max_pending_bytes = @config.tunnel_max_pending_bytes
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
          if e.rule.start_with?("FORWARDED-") || e.rule.start_with?("XFF-")
            # A malformed address field from a trusted proxy.
            @server.error(e, "proxy field")
            response.status = 400
            response.deliver("")
          elsif input_rule?(e.rule)
            rejected(transport, response, e, head)
          elsif e.rule != CANCELLED && e.rule != "TIMEOUT-WRITE"
            failed(transport, response, e, head)
          end
        rescue StandardError, ScriptError, SystemStackError => e
          failed(transport, response, e, head)
        end
      ensure
        release(transport)
        close_files(request)
        @server.counters.count("cookie.skipped") if request.cookies_skipped > 0
        @server.stream_finished(@id, transport, request, transport.queue_seconds)
      end

      # Called by Transport when the pool took no thread for the request
      # in time.
      #: (Transport) -> void
      def refuse(transport)
        @server.counters.count("refused.pool", @id)
        @server.counters.request_finished(@id)
        locked do
          @engine.reset(transport.stream_id, HTTP2::Frame::REFUSED_STREAM)
          @transports.delete(transport.stream_id)
          @last_active = now
          @want_write = true
        end
      end

      private

      # With the mutex held: applies the events of the engine to the
      # transports. Dispatch happens after the mutex is released.
      #: () -> void
      def events
        while true
          code = @engine.next_event
          break if code == HTTP2::Connection::EVENT_NONE

          id = @engine.event_stream_id
          transport = @transports[id]
          case code
          when HTTP2::Connection::EVENT_HEADERS
            stream = @engine.stream(id)
            next if stream.nil?

            transport = Transport.new(self, id, stream.fields, stream.content_length, @last_input)
            if stream.content_length > @config.max_body_size && !stream.tunnel
              too_large(id)
              next
            end
            transport.health = health?(stream.fields)
            transport.metrics = !transport.health && metrics?(stream.fields)
            @transports[id] = transport
            if stream.tunnel
              # A tunnel has no end of the request to wait for.
              transport.tunnel = true
              ready(transport)
            elsif !stream.remote_closed && expect_continue?(stream.fields)
              @engine.send_head(id, 100, EMPTY_FIELDS, false)
            end
          when HTTP2::Connection::EVENT_DATA
            stream = @engine.event_source
            body(transport, @engine.take_body(stream)) if transport && stream
          when HTTP2::Connection::EVENT_END_STREAM
            next if transport.nil?

            stream = @engine.event_source
            transport.request_trailers = stream.trailers if stream
            transport.ended = true
            transport.broadcast
            ready(transport)
          when HTTP2::Connection::EVENT_RESET
            next if transport.nil?

            transport.reset_code = @engine.event_error_code
            transport.broadcast
            unless transport.dispatched
              release_preconsumed(transport)
              @transports.delete(id)
            end
          when HTTP2::Connection::EVENT_WINDOW
            if id == 0
              @transports.each_value do |one|
                one.woken = true if one.tunnel
                one.broadcast
              end
            elsif transport
              transport.woken = true if transport.tunnel
              transport.broadcast
            end
          when HTTP2::Connection::EVENT_REFUSED
            @server.counters.count("refused.request")
          when HTTP2::Connection::EVENT_CLOSE
            @server.counters.count("connection.error")
            @closing = true
          end
        end
        @want_write = true if @engine.output_size > 0
      end

      # With the mutex held: takes request body bytes. Bytes within the
      # buffer limit are consumed on arrival, so the peer continues to
      # send before the app reads.
      #: (Transport, String) -> void
      def body(transport, chunk)
        size = chunk.bytesize
        transport.received += size
        if transport.received > @config.max_body_size && !transport.tunnel
          over_limit(transport)
          return
        end
        transport.push_chunk(chunk)
        room = @config.body_buffer_limit - (transport.received - size)
        conn_room = @config.connection_window_size - @preconsumed_total
        if !transport.dispatched && room > 0 && conn_room > 0
          eager = size < room ? size : room
          eager = conn_room if conn_room < eager
          @engine.consume(transport.stream_id, eager)
          transport.preconsumed += eager
          @preconsumed_total += eager
        end
        transport.broadcast
        ready(transport) if transport.received > @config.body_buffer_limit
      end

      # With the mutex held.
      #: (Transport) -> void
      def release_preconsumed(transport)
        return if transport.preconsumed == 0

        @preconsumed_total -= transport.preconsumed
        @preconsumed_total = 0 if @preconsumed_total < 0
        transport.preconsumed = 0
      end

      # With the mutex held.
      #: (Transport) -> void
      def ready(transport)
        return if transport.dispatched

        transport.dispatched = true
        transport.queued_at = @last_input
        if transport.health
          answer_health(transport)
        elsif transport.metrics
          answer_metrics(transport)
        else
          @to_dispatch << transport
        end
      end

      # With the mutex held: answers a request whose body is above
      # Config#max_body_size with a 413 and ends the stream.
      #: (Integer) -> void
      def too_large(stream_id)
        @server.counters.count("limit.body")
        fields = Fields.new(HTTP2::HPACK::Block.new)
        fields.add("content-type", "text/plain")
        fields.add("content-length", LIMIT_BODY.bytesize.to_s)
        fields.add(DATE, @server.date)
        @engine.send_head(stream_id, 413, fields, false)
        @engine.send_data(stream_id, LIMIT_BODY, 0, LIMIT_BODY.bytesize, true)
        @engine.reset(stream_id, HTTP2::Frame::NO_ERROR) if @engine.stream(stream_id)
        @closing = true if @engine.record_refusal(@last_input)
        @last_active = now
      end

      # With the mutex held: a body with no content-length passed the
      # limit while it arrived. A 413 while the response head is unsent,
      # RST_STREAM otherwise; the app thread sees a cancelled stream.
      #: (Transport) -> void
      def over_limit(transport)
        stream = @engine.stream(transport.stream_id)
        if stream && !stream.head_sent
          too_large(transport.stream_id)
        else
          @server.counters.count("limit.body")
          @engine.reset(transport.stream_id, HTTP2::Frame::CANCEL)
        end
        transport.reset_code = HTTP2::Frame::CANCEL
        transport.broadcast
        unless transport.dispatched
          release_preconsumed(transport)
          @transports.delete(transport.stream_id)
        end
      end

      # Fields with the date field, for a response the server writes
      # itself (RFC 9110 6.6.1).
      #: () -> Fields
      def dated
        fields = Fields.new(HTTP2::HPACK::Block.new)
        fields.add(DATE, @server.date)
        fields
      end

      #: (Fields) -> bool
      def expect_continue?(fields)
        value = fields.get(HTTP2::FieldName::EXPECT)
        return false if value.nil? || value.bytesize != 12

        i = 0
        while i < 12
          byte = value.getbyte(i)
          byte += 32 if byte >= 0x41 && byte <= 0x5a
          return false if byte != CONTINUE_100.getbyte(i)

          i += 1
        end
        true
      end

      #: (Fields) -> bool
      def metrics?(fields)
        path = @config.metrics_path
        return false if path.nil? || !fields.value_equal?(HTTP2::FieldName::PATH, path)

        fields.value_equal?(HTTP2::FieldName::METHOD, GET) || fields.value_equal?(HTTP2::FieldName::METHOD, HEAD)
      end

      # With the mutex held: answers the metrics path on the reader
      # thread without hitting the app or waiting on the pool.
      #: (Transport) -> void
      def answer_metrics(transport)
        as_json = Metrics.json?(transport.fields)
        stats = @server.stats
        events = @server.counters.events_snapshot
        wid = @config.worker_id
        pid = wid >= 0 ? Process.pid : 0
        body = as_json ? Metrics.json(stats, events, worker_id: wid, pid: pid) : Metrics.prometheus(stats, events, worker_id: wid, pid: pid)
        fields = Fields.new(HTTP2::HPACK::Block.new)
        fields.add("content-type", as_json ? Metrics::JSON_CONTENT_TYPE : Metrics::PROMETHEUS_CONTENT_TYPE)
        fields.add("content-length", body.bytesize.to_s)
        fields.add(DATE, @server.date)
        head = transport.fields.value_equal?(HTTP2::FieldName::METHOD, HEAD)
        @engine.send_head(transport.stream_id, 200, fields, head)
        @engine.send_data(transport.stream_id, body, 0, body.bytesize, true) unless head
        @engine.reset(transport.stream_id, HTTP2::Frame::NO_ERROR) if @engine.stream(transport.stream_id)
        @transports.delete(transport.stream_id)
        @last_active = now
      end

      #: (Fields) -> bool
      def health?(fields)
        path = @config.health_path
        return false if path.nil? || !fields.value_equal?(HTTP2::FieldName::PATH, path)

        fields.value_equal?(HTTP2::FieldName::METHOD, GET) || fields.value_equal?(HTTP2::FieldName::METHOD, HEAD)
      end

      # With the mutex held: answers the health path on the reader
      # thread, so a busy pool does not delay the answer.
      #: (Transport) -> void
      def answer_health(transport)
        healthy = @server.healthy?
        @server.counters.count(HEALTH)
        body = healthy ? HEALTHY : UNHEALTHY
        fields = Fields.new(HTTP2::HPACK::Block.new)
        fields.add("content-type", "text/plain")
        fields.add("content-length", body.bytesize.to_s)
        fields.add(DATE, @server.date)
        head = transport.fields.value_equal?(HTTP2::FieldName::METHOD, HEAD)
        @engine.send_head(transport.stream_id, healthy ? 200 : 503, fields, head)
        @engine.send_data(transport.stream_id, body, 0, body.bytesize, true) unless head
        @engine.reset(transport.stream_id, HTTP2::Frame::NO_ERROR) if @engine.stream(transport.stream_id)
        @transports.delete(transport.stream_id)
        @last_active = now
      end

      # Gives each request that became ready to the pool, except one
      # candidate returned for read_loop to hand off via take_over once
      # reading stops.
      #: () -> Transport?
      def dispatch
        own = nil
        until @to_dispatch.empty?
          transport = @to_dispatch.shift
          if transport.tunnel
            @server.counters.request_started(nil, @id)
            start_tunnel(transport)
          elsif own.nil? && !@closing
            own = transport
          else
            @server.counters.request_started(DISPATCH_POOL, @id)
            @server.pool.submit(transport)
          end
        end
        own
      end

      # Runs the app for an extended CONNECT request on a thread of its
      # own, outside the pool, or answers 503 at the limit of tunnels.
      #: (Transport) -> void
      def start_tunnel(transport)
        if @server.tunnel_started
          @server.counters.count(DISPATCH_TUNNEL)
          Thread.new do
            Thread.current.name = TUNNEL_THREAD
            begin
              run(transport)
            ensure
              @server.tunnel_finished
            end
          end
        else
          @server.counters.count("refused.tunnel")
          @server.counters.request_finished
          locked do
            fields = dated
            fields.add("retry-after", @config.tunnel_retry_after.to_s) if @config.tunnel_retry_after > 0
            @engine.send_head(transport.stream_id, 503, fields, true)
            @engine.reset(transport.stream_id, HTTP2::Frame::NO_ERROR) if @engine.stream(transport.stream_id)
            @closing = true if @engine.record_refusal(@last_input)
            release_preconsumed(transport)
            @transports.delete(transport.stream_id)
            @last_active = now
            @want_write = true
          end
        end
      end

      # Closes the files sink that the app passed to Request#form.
      #: (Request) -> void
      def close_files(request)
        request.close
      rescue StandardError, ScriptError, SystemStackError => e
        @server.error(e, "files sink")
      end

      # Whether a rule id is one of the app-data parsers, raised when the
      # app read the query, the form or a field value.
      #: (String) -> bool
      def input_rule?(rule)
        rule.start_with?("QUERY-") || rule.start_with?("MULTIPART-") || rule.start_with?("CONTENT-TYPE-") ||
          rule.start_with?("CONTENT-DISPOSITION-") || rule.start_with?("ACCEPT-") || rule.start_with?("RANGE-") ||
          rule == "REQUEST-CHARSET" || rule == "WEBSOCKET-VERSION" || rule == "WEBSOCKET-PROTOCOL" ||
          rule == "WEBSOCKET-EXTENSIONS"
      end

      # A request that an app-data parser refused: a 400 with the rule
      # id as the body, or a 415 for REQUEST-CHARSET, while the response
      # head is unsent, and RST_STREAM after the response head.
      #: (Transport, Response, Error, bool) -> void
      def rejected(transport, response, error, head)
        @server.counters.count("rejected.input")
        if response.head_sent?
          transport.reset(HTTP2::Frame::INTERNAL_ERROR)
        else
          answer = Response.new(transport, head)
          answer.status = error.rule == "REQUEST-CHARSET" ? 415 : 400
          answer["content-type"] = "text/plain"
          answer["sec-websocket-version"] = WebSocket::VERSION if error.rule == "WEBSOCKET-VERSION"
          answer.deliver(error.rule)
        end
      rescue Error
        nil
      end

      # An error from the app: a 500 while the response head is unsent,
      # and RST_STREAM after the response head.
      #: (Transport, Response, StandardError, bool) -> void
      def failed(transport, response, error, head)
        @server.error(error, "app")
        if response.head_sent?
          transport.reset(HTTP2::Frame::INTERNAL_ERROR)
        else
          answer = Response.new(transport, head)
          answer.status = 500
          answer.deliver("")
        end
      rescue Error
        nil
      end

      # After the app returned: resets a stream whose request is
      # unfinished (RFC 9113 8.1), and forgets the transport.
      #: (Transport) -> void
      def release(transport)
        draining_idle = false
        locked do
          if @engine.stream(transport.stream_id)
            @engine.reset(transport.stream_id, transport.ended ? HTTP2::Frame::INTERNAL_ERROR : HTTP2::Frame::NO_ERROR)
            @want_write = true
          end
          release_preconsumed(transport)
          @transports.delete(transport.stream_id)
          @last_active = now
          draining_idle = @draining && @transports.empty?
        end
        @io.close_read if draining_idle
      rescue IOError, SystemCallError
        nil
      end
    end
  end
end
