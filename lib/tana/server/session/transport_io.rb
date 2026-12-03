module Tana
  class Server
    # Transport I/O methods called by app threads and output budget
    # backpressure of Tana::Server::Session.
    class Session
      # Called by Transport, on an app thread.

      #: (Transport) -> bool
      def cancelled?(transport)
        @mutex.synchronize { @dead || transport.reset_code >= 0 }
      end

      #: () -> bool
      def draining?
        @server.stopping?
      end

      #: (Transport) -> String?
      def read(transport)
        locked do
          while true
            transport.check_body
            return transport.read_spool if transport.spooled?

            chunk = transport.shift_chunk
            if chunk
              Pool.progress
              consumed(transport, chunk.bytesize)
              return chunk
            end
            return nil if transport.ended

            check(transport)
            transport.wait_on(@mutex)
          end
        end
      end

      # Waits up to seconds for a body chunk or the end of the request
      # (1), or for a wake (2): a call of wake, send window for the
      # stream, or output below the high water mark after send_some
      # found it above. 0 after the time.
      #: (Transport, Float) -> Integer
      def wait(transport, seconds)
        result = 0
        deadline = now + seconds
        locked do
          while true
            if !transport.chunks_empty? || transport.ended
              result = 1
              break
            end
            if transport.woken
              transport.woken = false
              result = 2
              break
            end
            check(transport)
            left = deadline - now
            break if left <= 0.0

            transport.wait_on(@mutex, left)
          end
        end
        result
      end

      # Makes the wait of the transport return 2.
      #: (Transport) -> void
      def wake(transport)
        locked do
          transport.woken = true
          transport.broadcast
        end
      end

      # Gives the engine the bytes from offset that the send windows
      # take now, and returns the count. Does not wait: 0 with no window
      # and with the output above the connection or stream budget.
      #: (Transport, String, Integer) -> Integer
      def send_some(transport, bytes, offset)
        accepted = 0
        locked do
          check(transport)
          if output_full?(transport)
            transport.wants_output = true
          else
            want = bytes.bytesize - offset
            budget = data_budget(transport)
            want = budget if want > budget
            before = @engine.output_size
            accepted = @engine.send_data(transport.stream_id, bytes, offset, want, false)
            raise Error.new(CANCELLED, "the stream is closed") if accepted < 0

            transport.output_bytes += @engine.output_size - before
            @want_write = true if accepted > 0
          end
        end
        accepted
      end

      #: (Transport, Integer, Fields, bool) -> void
      def send_head(transport, status, fields, end_stream)
        fields.set(DATE, @server.date) if status >= 200 && !fields.include?(DATE)
        need_flush = @mutex.synchronize do
          check(transport)
          output_full?(transport)
        end
        write_now if need_flush
        locked do
          check(transport)
          wait_for_writer(transport)
          before = @engine.output_size
          raise Error.new(CANCELLED, "the stream is closed") unless @engine.send_head(transport.stream_id, status, fields, end_stream)

          transport.response_status = status if status >= 200
          transport.output_bytes += @engine.output_size - before
          @want_write = true
        end
      end

      #: (Transport, String, bool) -> void
      def send_data(transport, bytes, end_stream)
        write_body(transport, bytes, end_stream, 0, EMPTY_FIELDS)
      end

      # A response head and the whole body, in one write when the send
      # windows take the body.
      #: (Transport, Integer, Fields, String) -> void
      def send_response(transport, status, fields, bytes)
        fields.set(DATE, @server.date) unless fields.include?(DATE)
        write_body(transport, bytes, true, status, fields)
      end

      # Sends the response head when status is above 0, then the bytes
      # as far as the send windows allow, flushing directly via write_now
      # before parking on the writer thread or send window.
      #: (Transport, String, bool, Integer, Fields) -> void
      def write_body(transport, bytes, end_stream, status, fields)
        whole = end_stream && status > 0
        offset = 0
        length = bytes.bytesize
        head_pending = status > 0
        want_write = false
        begin
          while true
            need_flush = false
            need_window_wait = false
            done = false
            @mutex.synchronize do
              check(transport)
              if output_full?(transport)
                need_flush = true
              else
                if head_pending
                  before = @engine.output_size
                  raise Error.new(CANCELLED, "the stream is closed") unless @engine.send_head(transport.stream_id, status, fields, false)

                  transport.response_status = status if status >= 200
                  transport.output_bytes += @engine.output_size - before
                  @want_write = true
                  want_write = true
                  head_pending = false
                end
                if output_full?(transport)
                  need_flush = true
                else
                  chunk_len = length - offset
                  budget = data_budget(transport)
                  if chunk_len > budget
                    chunk_len = budget
                    chunk_end = false
                  else
                    chunk_end = end_stream
                  end
                  before = @engine.output_size
                  accepted = @engine.send_data(transport.stream_id, bytes, offset, chunk_len, chunk_end)
                  raise Error.new(CANCELLED, "the stream is closed") if accepted < 0

                  transport.output_bytes += @engine.output_size - before
                  transport.response_bytes += accepted unless transport.tunnel && transport.response_status == 200
                  if accepted > 0
                    Pool.progress unless transport.tunnel
                    credit_write(transport, accepted)
                    offset += accepted
                  end
                  @want_write = true
                  want_write = true
                  if offset == length
                    done = true
                  elsif accepted > 0 && output_full?(transport)
                    need_flush = true
                  else
                    need_window_wait = true
                  end
                end
              end
            end

            break if done

            if need_flush
              write_now
              want_write = false
              @mutex.synchronize do
                check(transport)
                if output_full?(transport)
                  if whole && defer?(transport) && defer(transport, bytes, offset, head_pending ? status : 0, fields)
                    want_write = @want_write
                    return
                  end

                  begin
                    wait_for_writer(transport, whole && !transport.undeferrable)
                  ensure
                    want_write = @want_write
                  end
                end
              end
            elsif need_window_wait
              write_now
              want_write = false
              @mutex.synchronize do
                check(transport)
                unless @engine.send_capacity(transport.stream_id) > 0
                  if whole && defer?(transport) && defer(transport, bytes, offset, 0, fields)
                    want_write = @want_write
                    return
                  end

                  left = @config.write_timeout - transport.write_wait
                  if left <= 0.0
                    @server.counters.count("timeout.write", @id)
                    @engine.reset(transport.stream_id, HTTP2::Frame::CANCEL)
                    transport.reset_code = HTTP2::Frame::CANCEL
                    @want_write = true
                    want_write = true
                    raise Error.new("TIMEOUT-WRITE", "no send window within #{@config.write_timeout} seconds")
                  end
                  left = DEFER_AFTER if whole && left > DEFER_AFTER && !transport.undeferrable
                  begin
                    await_output(transport, left) { |seconds| transport.wait_on(@mutex, seconds) }
                  ensure
                    want_write = @want_write
                  end
                end
              end
            end
          end
        ensure
          write_now if want_write
        end
      end

      #: (Transport, Fields) -> void
      def send_trailers(transport, fields)
        locked do
          check(transport)
          raise Error.new(CANCELLED, "the stream is closed") unless @engine.send_trailers(transport.stream_id, fields)

          @want_write = true
        end
      end

      #: (Transport, Integer) -> void
      def reset(transport, code)
        locked do
          @engine.reset(transport.stream_id, code)
          transport.reset_code = code if transport.reset_code < 0
          @want_write = true
        end
      end

      private

      # With the mutex held, after the output of the engine was taken:
      # clears per-stream output budgets, wakes the threads that wait for
      # output room, and wakes tunnels whose send_some found output full.
      #: () -> void
      def output_taken
        @output_taken.broadcast
        @transports.each_value do |transport|
          transport.output_bytes = 0
          next unless transport.wants_output

          transport.wants_output = false
          transport.woken = true
          transport.broadcast
        end
        pump_deferred unless @deferred.empty?
      end

      # With the mutex held: waits while the connection output is above
      # the high water mark or the stream has exhausted its output budget.
      # With grace, returns after one short wait.
      #: (Transport, ?bool) -> void
      def wait_for_writer(transport, grace = false)
        while output_full?(transport)
          kick_writer if @want_write || @engine.output_size > 0
          left = @config.write_timeout - transport.write_wait
          if left <= 0.0
            @server.counters.count("timeout.write", @id)
            @engine.reset(transport.stream_id, HTTP2::Frame::CANCEL)
            transport.reset_code = HTTP2::Frame::CANCEL
            @want_write = true
            raise Error.new("TIMEOUT-WRITE", "output did not drain within #{@config.write_timeout} seconds")
          end
          left = DEFER_AFTER if grace && left > DEFER_AFTER
          await_output(transport, left) { |seconds| @output_taken.wait(@mutex, seconds) }
          check(transport)
          return if grace
        end
      end

      # With the mutex held: one wait of an app thread for output room.
      # Gives up on a slow client that holds too many threads.
      #: (Transport, Float) { (Float) -> void } -> void
      def await_output(transport, left)
        start = now
        if transport.tunnel
          yield left
          transport.write_wait += now - start
          return
        end

        key = client_key(transport)
        waits = @server.output_waits
        transport.blocked_from = transport.response_bytes if transport.blocked_from < 0
        waits.enter(key)
        shed = false
        begin
          shed = waits.shed?(key, 0.0, 0, true) if @response_budget.exhausted?(key)
          unless shed
            yield left < OutputWaits::SLICE ? left : OutputWaits::SLICE
            seconds = now - start
            transport.write_wait += seconds
            transport.blocked_seconds += seconds
            shed = waits.shed?(key, transport.blocked_seconds, transport.response_bytes - transport.blocked_from)
          end
        ensure
          waits.leave(key)
        end
        return if !shed || @dead || transport.reset_code >= 0

        @server.counters.count("limit.output_wait", @id)
        @engine.reset(transport.stream_id, HTTP2::Frame::CANCEL)
        transport.reset_code = HTTP2::Frame::CANCEL
        @want_write = true
        raise Error.new("TIMEOUT-WRITE", "the client reads too slowly for the busy app threads")
      end

      # With the mutex held: reports count body bytes as read by the app.
      #: (Transport, Integer) -> void
      def consumed(transport, count)
        if transport.preconsumed >= count
          transport.preconsumed -= count
          return
        end

        @engine.consume(transport.stream_id, count - transport.preconsumed)
        transport.preconsumed = 0
        @want_write = true
      end
    end
  end
end
