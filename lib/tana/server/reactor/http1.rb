module Tana
  class Server
    class Reactor
      # Single-fiber HTTP/1.1 connection (reuses parser, transport, and buffers).
      class HTTP1Connection
        include Server::HTTP1::Serving

        DISPATCH_FIBER = "dispatch.fiber".freeze

        attr_reader :id

        def initialize(reactor, io, peer_address, scheme, id, first, tls_verified = false)
          @server = reactor
          @io = io
          @peer_address = peer_address
          @scheme = scheme
          @tls_verified = tls_verified
          @id = id
          @buffer = first
          @chunk = String.new(encoding: Encoding::BINARY, capacity: READ_SIZE)
          @parser = Tana::HTTP1::Request.new
          @transport = HTTP1Transport.new(self, io, reactor, @buffer, @chunk)
          @response = nil
          @closing = false
          @request_count = 0
          @head_request = false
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

            if @yielded
              streak = 0
            elsif @server.connection_count > 1
              streak += 1
              if streak >= 4
                streak = 0
                sched = @server.scheduler
                sched.respond_to?(:yield_fiber) ? sched.yield_fiber : sleep(0)
              end
            end
          end
        rescue IOError, SystemCallError
          nil
        rescue Error => e
          @server.error(e, "reactor http1") unless e.rule == STREAM_CANCELLED || e.rule == TIMEOUT_WRITE
        rescue StandardError, ScriptError, SystemStackError => e
          @server.error(e, "reactor http1")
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

        def wait_for_head(seconds, _idle)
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
          @woken = false
          @waiter = nil
        end

        def prepare(fields, parser, stream_id)
          super
          @woken = false
          @waiter = nil
        end

        def cancelled?
          @closed || @reset_code >= 0
        end

        def wait(seconds)
          return 1 if !@buffer.empty? || @eof
          return 1 if fill_tunnel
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

            fill_tunnel
            1
          rescue WAKE_SIGNAL
            @woken = false
            2
          ensure
            @waiter = nil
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
              @server.scheduler.fiber_interrupt(waiter, WAKE_SIGNAL.new)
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
