module Tana
  class Server
    class Reactor
      # Single-fiber HTTP/1.1 connection (reuses parser, transport, and buffers).
      class HTTP1Connection
        include Server::HTTP1::Serving

        DISPATCH_FIBER = "dispatch.fiber".freeze
        TURN_SECONDS = 0.00025

        attr_reader :id

        def initialize(reactor, io, peer_address, scheme, id, first, tls_verified = false, proxy_protocol = false)
          @server = reactor
          @io_event = defined?(IOEventScheduler) && reactor.scheduler.is_a?(IOEventScheduler)
          @io = io
          @peer_address = peer_address
          @scheme = scheme
          @tls_verified = tls_verified
          @proxy_protocol = proxy_protocol
          @id = id
          @buffer = first
          @chunk = reactor.head_buffer
          @plain = scheme == Request::HTTP
          @parser = nil
          @transport = HTTP1Transport.new(self, io, reactor, @buffer, String.new(encoding: Encoding::BINARY))
          @response = nil
          @closing = false
          @request_count = 0
          @head_request = false
          @refused = false
          @finished_request = nil
          @finished_response = nil
          @finished_queue = 0.0
          @yielded = false
        end

        def going_away
          @closing = true
          ws = @response&.websocket
          ws&.shutdown(WebSocket::GOING_AWAY, EMPTY)
        end

        def close
          @closing = true
          @transport.disable_keep_alive
          @transport.close
        end

        def closing?
          @closing
        end

        def run
          streak = 0
          while !@closing && (@request_count == 0 || !@server.stopping?)
            @yielded = false
            break unless serve_one

            # Let the rest of the selector batch run before rearming a slow connection.
            if @io_event && @buffer.empty? && now - @transport.started_at >= TURN_SECONDS
              streak = 0
              @server.yield_turn
            elsif @yielded
              streak = 0
            else
              streak += 1
              if streak >= 4
                streak = 0
                @server.yield_turn
              end
            end
          end
          linger
        rescue IOError, SystemCallError
          nil
        rescue Error => e
          @server.error(e, "reactor http1") unless e.rule == STREAM_CANCELLED || e.rule == TIMEOUT_WRITE
        rescue StandardError, ScriptError, SystemStackError => e
          @server.error(e, "reactor http1")
        ensure
          @server.recycle_http1_parser(@parser) if @parser
        end

        private

        def now
          Process.clock_gettime(Process::CLOCK_MONOTONIC)
        end

        def dispatch(transport)
          @server.counters.request_started(DISPATCH_FIBER)
          execute(transport)
        end

        def execute(transport)
          call_app(transport, 0.0)
        end

        def track_response(response)
          @response = response
        end

        def request_parser
          @parser ||= @server.take_http1_parser
        end

        def wait_for_head(seconds, idle)
          if idle && @parser
            @server.recycle_http1_parser(@parser)
            @parser = nil
            @transport.release_request
          end
          @yielded = true
          @io.wait_readable(seconds)
        end

        def write_raw(bytes)
          @transport.write_raw(bytes)
        end
      end

      # Lock-free, pipe-free HTTP/1.1 Transport for Reactor::HTTP1Connection.
      class HTTP1Transport < Server::HTTP1::BaseTransport
        attr_reader :fields, :version, :stream_id, :started_at, :reset_code

        def initialize(connection, io, reactor, buffer, read_scratch)
          super
          @reads = 0
          @woken = false
          @waiter = nil
        end

        def prepare(fields, parser, stream_id)
          super
          @woken = false
          @waiter = nil
        end

        def release_request
          release_body
          @fields = EMPTY_FIELDS
          @chunked_decoder = nil
          @request_trailers = nil
          @out.clear
        end

        def cancelled?
          @closed || @reset_code >= 0
        end

        def read_more_body
          count_read
          super
        end

        def fill_tunnel
          count_read
          super
        end

        def count_read
          @reads += 1
          return if @reads < 4

          @reads = 0
          @server.yield_turn
        end

        def wait(seconds)
          return 1 if !@buffer.empty? || @eof
          return 1 if !@write_needs_read && fill_tunnel
          # Schedulers without interrupts need a bounded wait for queued frames.
          poll = seconds > 0.05 && !@server.scheduler.respond_to?(:fiber_interrupt)
          seconds = 0.05 if poll
          @waiter = Fiber.current
          begin
            if @woken
              @woken = false
              return 2
            end

            if @wants_write
              ready = @io.wait_writable(seconds)
              if ready
                @wants_write = false
                return 2
              end
              return poll ? 2 : 0
            end
            ready = @io.wait_readable(seconds)
            return poll ? 2 : 0 unless ready
            if @write_needs_read
              @write_needs_read = false
              return 2
            end

            fill_tunnel
            1
          rescue WAKE_SIGNAL
            @woken = false
            2
          ensure
            @waiter = nil
            @wake_signal = nil
          end
        rescue IOError, SystemCallError
          @eof = true
          1
        end

        def wake
          @server.post_on_reactor do
            @woken = true
            waiter = @waiter
            if waiter&.alive? && @server.scheduler.respond_to?(:fiber_interrupt)
              @waiter = nil
              signal = @wake_signal = WAKE_SIGNAL.new
              @server.scheduler.fiber_interrupt(waiter, signal) { @wake_signal.equal?(signal) }
            end
          end
          nil
        end

        def send_some(bytes, offset)
          raise Error.new("STREAM-CANCELLED", "the connection is closed") if cancelled?
          return 0 unless @server.on_reactor?

          super
        end

        def deferred_send?
          !@server.on_reactor?
        end

        def flush_deferred(&block)
          @server.sync_on_reactor(&block)
          nil
        end

        def send_data(bytes, end_stream)
          return super if @server.on_reactor?

          @server.call_on_reactor { super(bytes, end_stream) }
        end

        def write_raw(bytes)
          write_all(bytes)
        end

        def reset(code)
          @reset_code = code
          @keep_alive = false
          close
        end

        def close
          return if @closed

          @closed = true
          @io.close unless @keep_alive
        rescue IOError, SystemCallError
          nil
        end

        private

        def write_all(bytes)
          @writing_bytes = bytes.bytesize
          super
        ensure
          if @reserved_output
            @server.response_budget.release(@output_key, @writing_bytes)
            @reserved_output = false
          end
        end

        def write_blocked(_seconds, _offset)
          return if @server.config.max_buffered_response_bytes <= 0

          budget = @server.response_budget
          if @reserved_output
            return unless budget.shed?(@output_key, @writing_bytes)
          else
            @output_key = budget.client_key(@connection.peer_address, @fields, @connection.tls_verified, @connection.proxy_protocol)
            @reserved_output = budget.reserve(@output_key, @writing_bytes)
            return if @reserved_output
          end

          @server.counters.count("limit.output")
          @keep_alive = false
          close
          raise Error.new("STREAM-CANCELLED", "response buffer budget exceeded")
        end

        def prepare_upgrade
          @woken = false
        end

        def finish_write
          @io.close_write unless @closed
        rescue IOError, SystemCallError
          nil
        end
      end
    end
  end
end
