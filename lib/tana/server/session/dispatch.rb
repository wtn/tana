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
        if @config.request_timing?
          wait = now - transport.queued_at
          transport.queue_seconds = wait > 0.0 ? wait : 0.0
        end
        return if transport.cancelled?

        begin
          request.local_port = (@local_port ||= Server.local_port(@io.to_io.local_address)) if @io
          @server.apply_proxy(request, @peer_address, fields, @scheme, @tls_verified, @proxy_protocol)
          if transport.tunnel
            response.websocket_timeouts(@config.tunnel_idle_timeout, @config.tunnel_pong_timeout, @config.tunnel_close_timeout)
            response.websocket_max_pending_bytes = @config.tunnel_max_pending_bytes
            response.websocket_input = InputLimit.new(@config, @server.body_budget, client_key(transport))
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
        rescue SystemExit, SignalException
          raise
        rescue Exception => e
          failed(transport, response, e, head)
        end
      ensure
        transport.request = request
        sent = release(transport)
        response.websocket_input&.release
        close_files(request)
        @server.counters.count("cookie.skipped") if request.cookies_skipped > 0
        @server.stream_finished(@id, transport, request, transport.queue_seconds) if sent
      end

      # Called by Transport when the pool took no thread for the request
      # in time.
      #: (Transport) -> void
      def refuse(transport)
        @server.counters.count("refused.pool", @id)
        @server.counters.request_finished(@id)
        admitted = nil
        locked do
          @engine.reset(transport.stream_id, HTTP2::Frame::REFUSED_STREAM)
          @pending_headers.release(transport.stream_id)
          @pool_requests -= 1
          release_preconsumed(transport)
          @transports.delete(transport.stream_id)
          @last_active = now
          @want_write = true
          admitted = admit_held
        end
        submit_held(admitted)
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
            begin
              transport.rewind_spool
            rescue SystemCallError, IOError => e
              @server.error(e, "body spool")
              spool_full(transport)
              next
            end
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
        pump_deferred unless @deferred.empty?
        @want_write = true if @engine.output_size > 0
      end

      # With the mutex held: takes request body bytes. Bytes within the
      # buffer limit are consumed on arrival, so the peer continues to
      # send before the app reads.
      #: (Transport, String) -> void
      def body(transport, chunk)
        size = chunk.bytesize
        if transport.app_done
          # The rest of an upload that the app has answered.
          @engine.consume(transport.stream_id, size)
          return
        end
        transport.received += size
        if transport.received > @config.max_body_size && !transport.tunnel
          over_limit(transport)
          return
        end
        if !transport.tunnel && !transport.dispatched && spool_body? &&
           (transport.spooled? || transport.received > @config.body_buffer_limit)
          was_spooled = transport.spooled?
          unless spool_chunk(transport, chunk)
            spool_full(transport)
            return
          end
          if was_spooled
            @engine.consume(transport.stream_id, size)
          else
            unconsumed = transport.received - transport.preconsumed
            transport.preconsumed = 0
            @engine.consume(transport.stream_id, unconsumed) if unconsumed > 0
          end
          return
        end
        unless transport.push_chunk(chunk, @peer_address, @tls_verified, @proxy_protocol)
          @counters.count("limit.body_buffer")
          @engine.reset(transport.stream_id, HTTP2::Frame::CANCEL)
          transport.reset_code = HTTP2::Frame::CANCEL
          release_preconsumed(transport)
          transport.broadcast
          @transports.delete(transport.stream_id) unless transport.dispatched
          return
        end
        # The body budgets bound these bytes. Without the credit, uploads
        # that stop would use up the window of the connection.
        room = @config.body_buffer_limit - (transport.received - size)
        if !transport.dispatched && room > 0
          eager = size < room ? size : room
          @engine.consume(transport.stream_id, eager)
          transport.preconsumed += eager
        end
        transport.broadcast
        ready(transport) if transport.received > @config.body_buffer_limit
      end

      #: () -> bool
      def spool_body?
        !@config.stream_request_bodies && @config.body_buffer_limit > 0
      end

      #: (Transport, String) -> bool
      def spool_chunk(transport, chunk)
        transport.spill_to_spool(chunk, @spool_budget, @peer_address, @tls_verified, @proxy_protocol)
      rescue SystemCallError, IOError => e
        @server.error(e, "body spool")
        false
      end

      # With the mutex held: refuses a request when the shared spool
      # budget is exhausted or disk spooling fails.
      #: (Transport) -> void
      def spool_full(transport)
        @counters.count("limit.body_spool")
        stream = @engine.stream(transport.stream_id)
        if stream && !stream.head_sent
          fields = dated
          fields.add("content-type", "text/plain")
          fields.add("content-length", "0")
          @engine.send_head(transport.stream_id, 503, fields, true)
          @engine.reset(transport.stream_id, HTTP2::Frame::NO_ERROR) if @engine.stream(transport.stream_id)
        else
          @engine.reset(transport.stream_id, HTTP2::Frame::CANCEL)
        end
        transport.reset_code = HTTP2::Frame::CANCEL
        @closing = true if @engine.record_refusal(@last_input)
        release_preconsumed(transport)
        transport.broadcast
        @transports.delete(transport.stream_id) unless transport.dispatched
        @last_active = now
      end

      # With the mutex held.
      #: (Transport) -> void
      def release_preconsumed(transport)
        transport.discard_chunks
        transport.preconsumed = 0
      end

      # With the mutex held.
      #: (Transport) -> void
      def ready(transport)
        return if transport.dispatched || transport.held

        transport.queued_at = @last_input
        if transport.health
          transport.dispatched = true
          answer_health(transport)
        elsif transport.metrics
          transport.dispatched = true
          answer_metrics(transport)
        elsif transport.tunnel
          # max_tunnels bounds the headers of open tunnels.
          @pending_headers.release(transport.stream_id)
          transport.dispatched = true
          @to_dispatch << transport
        elsif @pool_requests >= @pool_limit
          # The limit is of the server, so a refusal does not count against
          # the peer.
          return refuse_request(transport) if @held.length >= @config.max_queue

          transport.held = true
          @held << transport
        else
          take_slot(transport)
          @to_dispatch << transport
        end
      end

      # With the mutex held.
      #: (Transport) -> void
      def take_slot(transport)
        transport.dispatched = true
        @pool_requests += 1
        @pending_headers.hold(transport.stream_id)
      end

      # With the mutex held: the next held request when the connection has
      # an app thread free. A held request can have ended in the meantime.
      #: () -> Transport?
      def admit_held
        return nil if @pool_requests >= @pool_limit || @dead

        while (transport = @held.shift)
          next unless @transports[transport.stream_id].equal?(transport) && transport.reset_code < 0

          take_slot(transport)
          return transport
        end
        nil
      end

      # Without the mutex.
      #: (Transport?) -> void
      def submit_held(transport)
        return if transport.nil?

        @server.counters.request_started(DISPATCH_POOL, @id)
        @server.pool.submit(transport)
      end

      # With the mutex held: refuses the held requests that waited for
      # queue_timeout seconds at time.
      #: (Float) -> void
      def refuse_held(time)
        while (transport = @held[0]) && time >= transport.queued_at + @config.queue_timeout
          @held.shift
          refuse_request(transport) if @transports[transport.stream_id].equal?(transport)
        end
      end

      # With the mutex held.
      #: (Transport) -> void
      def refuse_request(transport)
        @server.counters.count("refused.pool", @id)
        @engine.reset(transport.stream_id, HTTP2::Frame::REFUSED_STREAM)
        release_preconsumed(transport)
        @transports.delete(transport.stream_id)
        @last_active = now
        @want_write = true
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
        @closing = true if @engine.record_rejection(@last_input)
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
        Metrics.enabled?(@config, @peer_address, @tls_verified, fields, @proxy_protocol)
      end

      # With the mutex held: answers the metrics path on the reader
      # thread without hitting the app or waiting on the pool.
      #: (Transport) -> void
      def answer_metrics(transport)
        as_json = Metrics.json?(transport.fields)
        body = Metrics.body(@server.stats, @server.counters.events_snapshot, @server.counters.histograms, @config, as_json)
        fields = Fields.new(HTTP2::HPACK::Block.new)
        fields.add("content-type", as_json ? Metrics::JSON_CONTENT_TYPE : Metrics::PROMETHEUS_CONTENT_TYPE)
        fields.add("content-length", body.bytesize.to_s)
        fields.add(DATE, @server.date)
        head = transport.fields.value_equal?(HTTP2::FieldName::METHOD, HEAD)
        @engine.send_head(transport.stream_id, 200, fields, head)
        send_builtin_body(transport, body) unless head
        retire(transport) unless transport.deferred_body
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
        send_builtin_body(transport, body) unless head
        retire(transport) unless transport.deferred_body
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
        key = @server.body_budget.address(@peer_address, transport.fields, @tls_verified, @proxy_protocol)
        if @server.tunnel_started(key)
          @server.counters.count(DISPATCH_TUNNEL)
          begin
            Thread.new do
              Thread.current.name = TUNNEL_THREAD
              begin
                run(transport)
              ensure
                @server.tunnel_finished(key)
              end
            end
            return
          rescue ThreadError
            @server.tunnel_finished(key)
          end
        end
        @server.counters.count("refused.tunnel")
        @server.counters.request_finished
        locked do
          fields = dated
          fields.add("retry-after", @config.tunnel_retry_after.to_s) if @config.tunnel_retry_after > 0
          @engine.send_head(transport.stream_id, 503, fields, true)
          @engine.reset(transport.stream_id, HTTP2::Frame::NO_ERROR) if @engine.stream(transport.stream_id)
          @closing = true if @engine.record_refusal(@last_input)
          @pending_headers.release(transport.stream_id)
          release_preconsumed(transport)
          @transports.delete(transport.stream_id)
          @last_active = now
          @want_write = true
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
          answer.status = error.rule == "WEBSOCKET-VERSION" ? 426 : (error.rule == "REQUEST-CHARSET" ? 415 : 400)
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
      # unfinished (RFC 9113 8.1), and forgets the transport. False while
      # a deferred response is unsent.
      #: (Transport) -> bool
      def release(transport)
        draining_idle = false
        sent = false
        admitted = nil
        locked do
          @pool_requests -= 1 unless transport.tunnel
          transport.app_done = true
          sent = transport.deferred_body.nil?
          if sent
            retire(transport)
            draining_idle = @draining && @transports.empty?
          else
            drop_headers(transport)
          end
          admitted = admit_held
        end
        submit_held(admitted)
        end_reading if draining_idle
        sent
      end

      # With the mutex held.
      #: (Transport) -> void
      def retire(transport)
        if @engine.stream(transport.stream_id)
          @engine.reset(transport.stream_id, transport.ended ? HTTP2::Frame::INTERNAL_ERROR : HTTP2::Frame::NO_ERROR)
          @want_write = true
        end
        @pending_headers.release(transport.stream_id)
        release_preconsumed(transport)
        @transports.delete(transport.stream_id)
        @last_active = now
      end
    end
  end
end
