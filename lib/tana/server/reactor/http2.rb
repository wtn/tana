module Tana
  class Server
    class Reactor
      # Single-threaded Fiber HTTP/2 session over Tana::HTTP2::Connection.
      class HTTP2Session
        include OutputBudget
        include SessionTimeouts

        EMPTY_FIELDS = Fields.new(HTTP2::HPACK::Block.new)
        CANCELLED = "STREAM-CANCELLED".freeze
        LIMIT_BODY = "LIMIT-BODY".freeze
        CONTINUE_100 = "100-continue".freeze
        DATE = "date".freeze
        HEAD = "HEAD".freeze
        GET = "GET".freeze
        HEALTHY = "ok\n".freeze
        UNHEALTHY = "unavailable\n".freeze
        DISPATCH_FIBER = "dispatch.fiber".freeze
        DISPATCH_TUNNEL = "dispatch.tunnel".freeze
        HEALTH = "health".freeze

        attr_reader :id, :engine, :reactor

        def initialize(reactor, io, peer_address, scheme, id, first, tls_verified = false)
          @reactor = reactor
          @config = reactor.config
          @counters = reactor.counters
          @io = io
          @peer_address = peer_address
          @tls_verified = tls_verified
          @scheme = scheme
          @id = id
          @first = first
          @engine = HTTP2::Connection.new(
            max_concurrent_streams: @config.max_concurrent_streams,
            initial_window_size: @config.initial_window_size,
            connection_window_size: @config.connection_window_size,
            max_header_list_size: @config.max_header_list_size,
          )
          health_path = @config.health_path
          @engine.health_path = health_path unless health_path.nil?
          @transports = {}
          @read_buffer = String.new(encoding: Encoding::BINARY, capacity: READ_SIZE)
          @dead = false
          @closing = false
          @draining = false
          @flushing = false
          @pending = HTTP2::HPACK::Block::EMPTY
          @started_at = now
          @last_input = @started_at
          @last_active = @started_at
          @ping_deadline = -1.0
          @flush_waiter = nil
          @preconsumed_total = 0
        end

        def dead?
          @dead
        end

        def goaway
          return if @dead

          @engine.goaway
          flush_output
        end

        def going_away
          return if @dead

          @draining = true
          @engine.goaway_final
          flush_output
          @io.close_read if @transports.empty?
        rescue IOError, SystemCallError
          nil
        end

        def close
          finish
        end

        def run
          @engine.start(@started_at)
          @engine.date = @reactor.date
          @engine.receive(@first, @started_at)
          process_events
          flush_output

          begin
            until @closing || @dead
              break if @draining && @transports.empty?
              break unless wait_for_output_drain

              result = @io.read_nonblock(READ_SIZE, @read_buffer, exception: false)
              break if result.nil?

              if result == :wait_readable
                deadline = next_deadline
                timeout = deadline < 0.0 ? 1.0 : deadline - now
                timeout = 0.0 if timeout < 0.0
                timeout = 1.0 if timeout > 1.0
                next if @io.wait_readable(timeout)

                time = now
                @engine.tick(time)
                timeouts(time)
                process_events
                flush_output
              else
                @last_input = now
                @ping_deadline = -1.0
                @engine.date = @reactor.date
                @engine.receive(@read_buffer, @last_input)
                deadline = next_deadline
                if deadline >= 0.0 && @last_input >= deadline
                  @engine.tick(@last_input)
                  timeouts(@last_input)
                end
                process_events
                flush_output
              end
            end
          rescue IOError, SystemCallError
            raise unless @draining
          end
          flush_output(@closing ? @config.linger_timeout : @config.write_timeout) if !@dead && (@closing || @draining)
          linger if @closing && !@dead
        rescue IOError, SystemCallError
          nil
        rescue StandardError, ScriptError, SystemStackError => e
          @reactor.error(e, "reactor http2")
        ensure
          finish
        end

        def flush_output(timeout = @config.write_timeout)
          return if @dead || @flushing

          @flushing = true
          begin
            while !@dead
              if @pending.empty?
                output = @engine.take_output
                break if output.empty?

                @pending = output
                output_taken
              end
              write_pending(timeout)
            end
          ensure
            @flushing = false
            wake_flush_waiter
          end
        end

        def check_stream(transport)
          raise Error.new(CANCELLED, "the connection is closed") if @dead
          return if transport.reset_code < 0

          raise Error.new(CANCELLED, "the stream was reset with code #{transport.reset_code}")
        end

        def consume(transport, count)
          if transport.preconsumed >= count
            transport.preconsumed -= count
            @preconsumed_total -= count
            @preconsumed_total = 0 if @preconsumed_total < 0
            return
          end

          used = transport.preconsumed
          @preconsumed_total -= used
          @preconsumed_total = 0 if @preconsumed_total < 0
          @engine.consume(transport.stream_id, count - used)
          transport.preconsumed = 0
          flush_output
        end

        def send_head(transport, status, fields, end_stream)
          fields.set(DATE, @reactor.date) if status >= 200 && !fields.include?(DATE)
          queue_head(transport, status, fields, end_stream)
          flush_output
        end

        def send_data(transport, bytes, end_stream)
          write_body(transport, bytes, end_stream, 0, EMPTY_FIELDS)
        end

        def send_response(transport, status, fields, bytes)
          fields.set(DATE, @reactor.date) unless fields.include?(DATE)
          write_body(transport, bytes, true, status, fields)
        end

        def send_trailers(transport, fields)
          wait_for_output(transport)
          raise Error.new(CANCELLED, "the stream is closed") unless @engine.send_trailers(transport.stream_id, fields)

          flush_output
        end

        def send_some(transport, bytes, offset)
          check_stream(transport)
          if output_full?(transport)
            transport.wants_output = true
            return 0
          end

          accepted = queue_data(transport, bytes, offset, false)
          flush_nonblock if accepted > 0
          accepted
        end

        def flush_nonblock
          return if @dead || @flushing

          while !@dead
            if @pending.empty?
              output = @engine.take_output
              break if output.empty?

              @pending = output
              output_taken
            end
            result = @io.write_nonblock(@pending, exception: false)
            if result == :wait_writable || result == :wait_readable
              Fiber.schedule do
                begin
                  flush_output
                rescue IOError, SystemCallError
                  finish
                end
              end
              break
            elsif result == @pending.bytesize
              @pending = HTTP2::HPACK::Block::EMPTY
            else
              @pending = @pending.byteslice(result, @pending.bytesize - result)
            end
          end
        rescue IOError, SystemCallError
          finish
        end

        def reset_stream(transport, code)
          @engine.reset(transport.stream_id, code)
          transport.reset_code = code if transport.reset_code < 0
          flush_output
        end

        private

        def now
          Process.clock_gettime(Process::CLOCK_MONOTONIC)
        end

        def write_pending(timeout)
          min_step = @config.min_body_rate > 0 ? @config.min_body_rate : 1
          written_since_mark = 0
          deadline = now + timeout
          while !@pending.empty? && !@dead
            result = @io.write_nonblock(@pending, exception: false)
            if result == :wait_writable || result == :wait_readable
              left = deadline - now
              if left <= 0.0
                @reactor.counters.count("timeout.write")
                finish
                raise IOError, "write timed out"
              end
              wait = left < 1.0 ? left : 1.0
              ready = result == :wait_readable ? @io.wait_readable(wait) : @io.wait_writable(wait)
              if !ready && now >= deadline
                @reactor.counters.count("timeout.write")
                finish
                raise IOError, "write timed out"
              end
            elsif result == @pending.bytesize
              @pending = HTTP2::HPACK::Block::EMPTY
              written_since_mark += result
              if written_since_mark >= min_step
                written_since_mark = 0
                deadline = now + timeout
              end
            else
              @pending = @pending.byteslice(result, @pending.bytesize - result)
              written_since_mark += result
              if written_since_mark >= min_step
                written_since_mark = 0
                deadline = now + timeout
              end
            end
          end
        rescue IOError, SystemCallError
          finish
          raise
        end

        def wait_for_output_drain
          limit = @config.output_high_water
          return true if limit <= 0

          deadline = -1.0
          while !@dead && !@closing && @engine.output_size >= limit
            unless @flushing
              flush_output
              next
            end
            deadline = now + @config.write_timeout if deadline < 0.0
            left = deadline - now
            if left <= 0.0
              @reactor.counters.count("timeout.write")
              finish
              return false
            end
            fiber = Fiber.current
            @flush_waiter = fiber
            begin
              @reactor.scheduler.block(self, left)
            ensure
              @flush_waiter = nil if @flush_waiter == fiber
            end
          end
          !@dead && !@closing
        end

        def wake_flush_waiter
          waiter = @flush_waiter
          if waiter&.alive?
            @flush_waiter = nil
            @reactor.scheduler.unblock(self, waiter)
          end
        end

        def output_taken
          wake_flush_waiter
          @transports.each_value do |transport|
            transport.output_bytes = 0
            next unless transport.wants_output

            transport.wants_output = false
            transport.wake_writer
            if transport.tunnel
              transport.woken = true
              transport.wake_reader
            end
          end
        end

        def wait_for_output(transport)
          check_stream(transport)
          deadline = -1.0
          while output_full?(transport)
            flush_output
            check_stream(transport)
            break unless output_full?(transport)

            transport.wants_output = true
            deadline = wait_for_credit(transport, deadline)
            check_stream(transport)
          end
        end

        def queue_head(transport, status, fields, end_stream)
          wait_for_output(transport)
          before = @engine.output_size
          raise Error.new(CANCELLED, "the stream is closed") unless @engine.send_head(transport.stream_id, status, fields, end_stream)

          transport.response_status = status if status >= 200
          transport.output_bytes += @engine.output_size - before
        end

        def queue_data(transport, bytes, offset, end_stream)
          remaining = bytes.bytesize - offset
          budget = data_budget(transport)
          length = remaining < budget ? remaining : budget
          before = @engine.output_size
          accepted = @engine.send_data(transport.stream_id, bytes, offset, length, end_stream && length == remaining)
          raise Error.new(CANCELLED, "the stream is closed") if accepted < 0

          transport.output_bytes += @engine.output_size - before
          transport.response_bytes += accepted unless transport.tunnel && transport.response_status == 200
          accepted
        end

        def write_body(transport, bytes, end_stream, status, fields)
          offset = 0
          deadline = -1.0
          queue_head(transport, status, fields, false) if status > 0
          while true
            wait_for_output(transport)
            accepted = queue_data(transport, bytes, offset, end_stream)
            offset += accepted
            deadline = -1.0 if accepted > 0
            flush_output
            break if offset == bytes.bytesize

            # The reader may have processed a reset or WINDOW_UPDATE during the flush.
            check_stream(transport)
            next if @engine.send_capacity(transport.stream_id) > 0

            deadline = wait_for_credit(transport, deadline)
          end
        end

        def wait_for_credit(transport, deadline)
          deadline = now + @config.write_timeout if deadline < 0.0
          left = deadline - now
          if left <= 0.0
            @counters.count("timeout.write")
            reset_stream(transport, HTTP2::Frame::CANCEL)
            raise Error.new("TIMEOUT-WRITE", "no output capacity within #{@config.write_timeout} seconds")
          end
          transport.wait_window(left)
          deadline
        end

        def process_events
          while true
            code = @engine.next_event
            break if code == HTTP2::Connection::EVENT_NONE

            id = @engine.event_stream_id
            transport = @transports[id]
            case code
            when HTTP2::Connection::EVENT_HEADERS
              stream = @engine.stream(id)
              next if stream.nil?

              if @transports.size >= @config.max_concurrent_streams
                @engine.reset(id, HTTP2::Frame::REFUSED_STREAM)
                @counters.count("refused.request")
                @closing = true if @engine.record_refusal(@last_input)
                next
              end
              transport = HTTP2Transport.new(self, id, stream.fields, stream.content_length, @last_input)
              if stream.content_length > @config.max_body_size && !stream.tunnel
                too_large(id)
                next
              end
              transport.health = health?(stream.fields)
              transport.metrics = !transport.health && metrics?(stream.fields)
              @transports[id] = transport
              if stream.tunnel
                transport.tunnel = true
                dispatch_stream(transport)
              elsif !stream.remote_closed && expect_continue?(stream.fields)
                @engine.send_head(id, 100, EMPTY_FIELDS, false)
              end
            when HTTP2::Connection::EVENT_DATA
              stream = @engine.event_source
              handle_body(transport, @engine.take_body(stream)) if transport && stream
            when HTTP2::Connection::EVENT_END_STREAM
              next if transport.nil?

              stream = @engine.event_source
              transport.request_trailers = stream.trailers if stream
              transport.ended = true
              transport.wake_reader
              dispatch_stream(transport)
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
                  one.wake_writer
                  one.wake_reader if one.tunnel
                end
              elsif transport
                transport.woken = true if transport.tunnel
                transport.wake_writer
                transport.wake_reader if transport.tunnel
              end
            when HTTP2::Connection::EVENT_REFUSED
              @reactor.counters.count("refused.request")
            when HTTP2::Connection::EVENT_CLOSE
              @reactor.counters.count("connection.error")
              @closing = true
            end
          end
        end

        def handle_body(transport, chunk)
          size = chunk.bytesize
          transport.received += size
          if transport.received > @config.max_body_size && !transport.tunnel
            stream = @engine.stream(transport.stream_id)
            if stream && !stream.head_sent
              too_large(transport.stream_id)
            else
              @reactor.counters.count("limit.body")
              @engine.reset(transport.stream_id, HTTP2::Frame::CANCEL)
            end
            transport.reset_code = HTTP2::Frame::CANCEL
            transport.broadcast
            unless transport.dispatched
              release_preconsumed(transport)
              @transports.delete(transport.stream_id)
            end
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
          transport.wake_reader
          dispatch_stream(transport) if transport.received > @config.body_buffer_limit
        end

        def release_preconsumed(transport)
          return if transport.preconsumed == 0

          @preconsumed_total -= transport.preconsumed
          @preconsumed_total = 0 if @preconsumed_total < 0
          transport.preconsumed = 0
        end

        def dispatch_stream(transport)
          return if transport.dispatched

          transport.dispatched = true
          if transport.health
            answer_health(transport)
          elsif transport.metrics
            answer_metrics(transport)
          elsif transport.tunnel
            if @reactor.tunnel_started
              @reactor.counters.count(DISPATCH_TUNNEL)
              @reactor.counters.request_started
              Fiber.schedule do
                begin
                  run_stream(transport)
                ensure
                  @reactor.tunnel_finished
                end
              end
            else
              @reactor.counters.count("refused.tunnel")
              fields = dated
              fields.add("retry-after", @config.tunnel_retry_after.to_s) if @config.tunnel_retry_after > 0
              @engine.send_head(transport.stream_id, 503, fields, true)
              @engine.reset(transport.stream_id, HTTP2::Frame::NO_ERROR) if @engine.stream(transport.stream_id)
              @closing = true if @engine.record_refusal(@last_input)
              release_preconsumed(transport)
              @transports.delete(transport.stream_id)
              @last_active = now
            end
          else
            @reactor.counters.request_started(DISPATCH_FIBER)
            Fiber.schedule { run_stream(transport) }
          end
        end

        def run_stream(transport)
          fields = transport.fields
          request = Request.new(fields, Body.new(transport, transport.body_length))
          head = fields.value_equal?(HTTP2::FieldName::METHOD, HEAD)
          response = Response.new(transport, head)
          return if transport.cancelled?

          begin
            @reactor.apply_proxy(request, @peer_address, fields, @scheme, @tls_verified)
            if transport.tunnel
              response.websocket_timeouts(@config.tunnel_idle_timeout, @config.tunnel_pong_timeout, @config.tunnel_close_timeout)
              response.websocket_max_pending_bytes = @config.tunnel_max_pending_bytes
            end
            @reactor.app.call(request, response)
            response.finish unless response.finished?
            websocket = response.websocket
            unless websocket.nil?
              websocket.close
              @reactor.counters.count("timeout.tunnel") if websocket.error == WebSocket::Connection::TIMEOUT
              @reactor.counters.count("tunnel.slow") if websocket.error == WebSocket::Connection::SLOW
            end
          rescue Error => e
            if e.rule.start_with?("FORWARDED-") || e.rule.start_with?("XFF-")
              @reactor.error(e, "proxy field")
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
          if @engine.stream(transport.stream_id)
            @engine.reset(transport.stream_id, transport.ended ? HTTP2::Frame::INTERNAL_ERROR : HTTP2::Frame::NO_ERROR)
            begin
              flush_output
            rescue IOError, SystemCallError
              finish
            end
          end
          release_preconsumed(transport)
          @transports.delete(transport.stream_id)
          @last_active = now
          begin
            request.close
          rescue StandardError, ScriptError, SystemStackError => e
            @reactor.error(e, "files sink")
          end
          @reactor.counters.count("cookie.skipped") if request.cookies_skipped > 0
          @reactor.stream_finished(@id, transport, request)
          if @draining && @transports.empty?
            begin
              @io.close_read
            rescue IOError, SystemCallError
              nil
            end
          end
        end

        def input_rule?(rule)
          rule.start_with?("QUERY-") || rule.start_with?("MULTIPART-") || rule.start_with?("CONTENT-TYPE-") ||
            rule.start_with?("CONTENT-DISPOSITION-") || rule.start_with?("ACCEPT-") || rule.start_with?("RANGE-") ||
            rule == "REQUEST-CHARSET" || rule == "WEBSOCKET-VERSION" || rule == "WEBSOCKET-PROTOCOL" ||
            rule == "WEBSOCKET-EXTENSIONS"
        end

        def rejected(transport, response, error, head)
          @reactor.counters.count("rejected.input")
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

        def failed(transport, response, error, head)
          @reactor.error(error, "app")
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

        def metrics?(fields)
          path = @config.metrics_path
          return false if path.nil? || !fields.value_equal?(HTTP2::FieldName::PATH, path)

          fields.value_equal?(HTTP2::FieldName::METHOD, GET) || fields.value_equal?(HTTP2::FieldName::METHOD, HEAD)
        end

        def answer_metrics(transport)
          as_json = Metrics.json?(transport.fields)
          stats = @reactor.stats
          events = @reactor.counters.events_snapshot
          wid = @config.worker_id
          pid = wid >= 0 ? Process.pid : 0
          body = as_json ? Metrics.json(stats, events, worker_id: wid, pid: pid) : Metrics.prometheus(stats, events, worker_id: wid, pid: pid)
          fields = Fields.new(HTTP2::HPACK::Block.new)
          fields.add("content-type", as_json ? Metrics::JSON_CONTENT_TYPE : Metrics::PROMETHEUS_CONTENT_TYPE)
          fields.add("content-length", body.bytesize.to_s)
          fields.add(DATE, @reactor.date)
          head = transport.fields.value_equal?(HTTP2::FieldName::METHOD, HEAD)
          @engine.send_head(transport.stream_id, 200, fields, head)
          @engine.send_data(transport.stream_id, body, 0, body.bytesize, true) unless head
          @engine.reset(transport.stream_id, HTTP2::Frame::NO_ERROR) if @engine.stream(transport.stream_id)
          @transports.delete(transport.stream_id)
          @last_active = now
        end

        def health?(fields)
          path = @config.health_path
          return false if path.nil? || !fields.value_equal?(HTTP2::FieldName::PATH, path)

          fields.value_equal?(HTTP2::FieldName::METHOD, GET) || fields.value_equal?(HTTP2::FieldName::METHOD, HEAD)
        end

        def answer_health(transport)
          healthy = @reactor.healthy?
          @reactor.counters.count(HEALTH)
          body = healthy ? HEALTHY : UNHEALTHY
          fields = Fields.new(HTTP2::HPACK::Block.new)
          fields.add("content-type", "text/plain")
          fields.add("content-length", body.bytesize.to_s)
          fields.add(DATE, @reactor.date)
          head = transport.fields.value_equal?(HTTP2::FieldName::METHOD, HEAD)
          @engine.send_head(transport.stream_id, healthy ? 200 : 503, fields, head)
          @engine.send_data(transport.stream_id, body, 0, body.bytesize, true) unless head
          @engine.reset(transport.stream_id, HTTP2::Frame::NO_ERROR) if @engine.stream(transport.stream_id)
          @transports.delete(transport.stream_id)
          @last_active = now
        end

        def too_large(stream_id)
          @reactor.counters.count("limit.body")
          fields = Fields.new(HTTP2::HPACK::Block.new)
          fields.add("content-type", "text/plain")
          fields.add("content-length", LIMIT_BODY.bytesize.to_s)
          fields.add(DATE, @reactor.date)
          @engine.send_head(stream_id, 413, fields, false)
          @engine.send_data(stream_id, LIMIT_BODY, 0, LIMIT_BODY.bytesize, true)
          @engine.reset(stream_id, HTTP2::Frame::NO_ERROR) if @engine.stream(stream_id)
          @closing = true if @engine.record_refusal(@last_input)
          @last_active = now
        end

        def dated
          fields = Fields.new(HTTP2::HPACK::Block.new)
          fields.add(DATE, @reactor.date)
          fields
        end

        def expect_continue?(fields)
          value = fields.get(HTTP2::FieldName::EXPECT)
          return false if value.nil? || value.bytesize != 12

          value.casecmp?(CONTINUE_100)
        end

        def finish
          return if @dead

          @dead = true
          wake_flush_waiter
          @transports.each_value(&:broadcast)
          @io.close
        rescue IOError, SystemCallError
          nil
        end
      end

      # Lock-free per-stream HTTP/2 Transport for Reactor::HTTP2Session.
      class HTTP2Transport < Tana::Transport
        attr_reader :stream_id, :fields, :content_length, :started_at
        attr_accessor :response_status, :response_bytes
        attr_accessor :rate_mark, :rate_bytes, :output_bytes, :wants_output
        attr_accessor :received, :preconsumed, :ended, :request_trailers, :dispatched, :reset_code, :tunnel, :woken, :health, :metrics

        def initialize(session, stream_id, fields, content_length, now)
          @session = session
          @scheduler = session.reactor.scheduler
          @stream_id = stream_id
          @fields = fields
          @content_length = content_length
          @chunks = nil
          @received = 0
          @preconsumed = 0
          @ended = false
          @request_trailers = nil
          @dispatched = false
          @reset_code = -1
          @tunnel = false
          @woken = false
          @health = false
          @metrics = false
          @started_at = now
          @rate_mark = now
          @rate_bytes = 0
          @output_bytes = 0
          @response_status = 0
          @response_bytes = 0
          @wants_output = false
          @read_waiter = nil
          @write_waiter = nil
        end

        def chunks_empty?
          @chunks.nil? || @chunks.empty?
        end

        def awaiting_body?
          !@ended && !@tunnel && @reset_code < 0
        end

        def push_chunk(chunk)
          (@chunks ||= []) << chunk
        end

        def wake_reader
          waiter = @read_waiter
          if waiter&.alive?
            @read_waiter = nil
            @scheduler.unblock(self, waiter)
          end
        end

        def wake_writer
          waiter = @write_waiter
          if waiter&.alive?
            @write_waiter = nil
            @scheduler.unblock(self, waiter)
          end
        end

        def broadcast
          wake_reader
          wake_writer
        end

        def wait_window(timeout)
          fiber = Fiber.current
          @write_waiter = fiber
          @scheduler.block(self, timeout)
        ensure
          @write_waiter = nil if @write_waiter == fiber
        end

        def body_length
          return @content_length if @content_length >= 0

          @ended ? @received : -1
        end

        def cancelled?
          @reset_code >= 0 || @session.dead?
        end

        def trailers
          @request_trailers
        end

        def read
          while true
            if @chunks && !@chunks.empty?
              chunk = @chunks.shift
              @session.consume(self, chunk.bytesize)
              return chunk
            end
            return nil if @ended

            @session.check_stream(self)
            fiber = Fiber.current
            @read_waiter = fiber
            begin
              @scheduler.block(self, nil)
            ensure
              @read_waiter = nil if @read_waiter == fiber
            end
          end
        end

        def wait(seconds)
          deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + seconds
          while true
            return 1 if (@chunks && !@chunks.empty?) || @ended
            if @woken
              @woken = false
              return 2
            end
            @session.check_stream(self)
            left = deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
            return 0 if left <= 0.0

            fiber = Fiber.current
            @read_waiter = fiber
            begin
              @scheduler.block(self, left)
            ensure
              @read_waiter = nil if @read_waiter == fiber
            end
          end
        end

        def wake
          @session.reactor.post_on_reactor do
            @woken = true
            wake_reader
          end
        end

        def send_some(bytes, offset)
          return 0 unless @session.reactor.on_reactor?

          @session.send_some(self, bytes, offset)
        end

        def deferred_send?
          !@session.reactor.on_reactor?
        end

        def flush_deferred(&block)
          @session.reactor.sync_on_reactor(&block)
          nil
        end

        def send_head(status, fields, end_stream)
          @session.send_head(self, status, fields, end_stream)
        end

        def send_data(bytes, end_stream)
          @session.send_data(self, bytes, end_stream)
        end

        def send_response(status, fields, body)
          @session.send_response(self, status, fields, body)
        end

        def send_trailers(fields)
          @session.send_trailers(self, fields)
        end

        def reset(code)
          @session.reset_stream(self, code)
        end
      end
    end
  end
end
