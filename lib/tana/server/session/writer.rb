module Tana
  class Server
    class Session
      private

      # With @mutex held: starts the writer thread lazily or wakes it.
      #: () -> void
      def kick_writer
        @want_write = false
        @writer_kick = true
        if @writer.nil?
          return if @dead || @stop_writer

          begin
            @writer = Thread.new { write_loop }
          rescue ThreadError
            @server.counters.count("refused.writer")
            @closing = true
            @io.close_read
            raise IOError, "writer thread unavailable"
          end
          @server.counters.count("writer.started")
        else
          @output_ready.signal
        end
      end

      # The last stream of a drained connection ended. close_read wakes the
      # reader, and is left to the writer: after it, a frame of the client
      # resets the connection on some systems, which drops unsent output.
      #: () -> void
      def end_reading
        @mutex.synchronize do
          @reading_ends = true
          kick_writer
        end
        nil
      rescue IOError, SystemCallError
        nil
      end

      # Non-blocking direct write on the calling thread; spills any
      # unwritten tail or contended write to the writer thread.
      #: () -> void
      def write_now
        unless @write_lock.try_lock
          @mutex.synchronize { kick_writer if @http2 }
          return
        end

        failed = false
        finished = false
        begin
          output = nil
          more = false
          @mutex.synchronize do
            if @http2
              @want_write = false
              if @pending.empty?
                output = @engine.take_output
                output_taken
                more = @engine.output_size > 0
                finished = !@finished_streams.empty?
              else
                kick_writer
              end
            end
          end
          return if output.nil? || output.bytesize == 0

          @pending = output
          written = @io.write_nonblock(output, exception: false)
          written = 0 if written == :wait_writable || written == :wait_readable
          if written == output.bytesize
            @pending = HTTP2::HPACK::Block::EMPTY
            @mutex.synchronize { kick_writer if @engine.output_size > 0 } if more
          else
            @pending = WriteBudget.tail(output, Integer(written))
            @mutex.synchronize { kick_writer }
          end
        rescue IOError, SystemCallError
          failed = true
        ensure
          @write_lock.unlock
        end
        finish if failed
        report_finished if finished
      end

      #: () -> void
      def write_loop
        while true
          http2 = false
          detached = false
          dead = false
          stop = false
          expired = false
          @mutex.synchronize do
            until @writer_kick || @dead || @stop_writer
              if @deferred.empty?
                @output_ready.wait(@mutex)
              elsif expire_deferred
                expired = true
                break
              else
                left = deferred_left
                @output_ready.wait(@mutex, left < 1.0 ? left : 1.0)
              end
            end
            @writer_kick = false
            http2 = @http2
            detached = @detached
            dead = @dead
            stop = @stop_writer
          end
          report_finished if expired
          break if detached || (!http2 && (dead || stop))
          next unless http2

          drain_output(stop && !@draining ? @config.linger_timeout : @config.write_timeout)
          ends = @mutex.synchronize do
            due = @reading_ends && !@dead && @engine.output_size == 0
            @reading_ends = false if due
            due
          end
          if ends
            Server.wait_sent(@io, @config.linger_timeout)
            @io.close_read
          end
          break if @mutex.synchronize { @dead || (@stop_writer && @engine.output_size == 0) }
        end
      rescue IOError, SystemCallError
        finish
      end

      #: () -> void
      def flush
        writer = nil
        http2 = false
        @mutex.synchronize do
          @stop_writer = true
          writer = @writer
          http2 = @http2
          @output_ready.broadcast if writer
        end
        if writer
          writer.join(@draining ? @config.drain_timeout : @config.linger_timeout)
        elsif http2
          drain_output(@draining ? @config.write_timeout : @config.linger_timeout)
        end
      end

      #: (Float) -> void
      def drain_output(timeout)
        finished = false
        @write_lock.synchronize do
          write_all(@pending, timeout) unless @pending.empty?
          while true
            # Only @pending refers to the output, so that write_all can
            # drop the part the socket took.
            @pending = @mutex.synchronize do
              taken = @engine.take_output
              output_taken
              finished ||= !@finished_streams.empty?
              taken
            end
            break if @pending.bytesize == 0

            write_all(@pending, timeout)
          end
        end
      ensure
        report_finished if finished
      end

      # Writes bytes within timeout seconds of blocked time. One KiB
      # restores one second, and blocked bytes count against the response
      # budget. With @write_lock held: @pending holds the unwritten part.
      #: (String, Float) -> void
      def write_all(bytes, timeout)
        @pending = bytes
        total = bytes.bytesize
        offset = 0
        reserved = 0
        while offset < total
          piece = offset == 0 ? bytes : bytes.byteslice(offset, total - offset)
          result = @io.write_nonblock(piece, exception: false)
          if result == :wait_writable || result == :wait_readable
            raise IOError, "connection closed" if dead?

            if offset > 0
              # The wait keeps only what the reservation counts.
              bytes = WriteBudget.tail(bytes, offset)
              piece = nil
              @pending = bytes
              total = bytes.bytesize
              offset = 0
            end
            # Responses fill the engine while this write waits.
            held = total + @mutex.synchronize { @engine.output_size }
            if held > reserved && @config.max_buffered_response_bytes > 0
              unless @response_budget.reserve(connection_key, held - reserved)
                @server.counters.count("limit.output", @id)
                raise IOError, "response buffer budget exceeded"
              end
              reserved = held
            end
            if reserved > 0 && @response_budget.shed?(connection_key, reserved)
              @server.counters.count("limit.output", @id)
              raise IOError, "response buffer needed for other clients"
            end
            left = timeout - @output_wait
            if left <= 0.0
              @server.counters.count("timeout.write", @id)
              raise IOError, "write timed out after #{timeout} seconds"
            end
            wait = left < 1.0 ? left : 1.0
            start = now
            result == :wait_readable ? @io.wait_readable(wait) : @io.wait_writable(wait)
            @output_wait += now - start
            raise IOError, "connection closed" if dead?
          else
            written = Integer(result)
            offset += written
            @output_wait = WriteBudget.credit(@output_wait, written) if @output_wait > 0.0
          end
        end
        @pending = HTTP2::HPACK::Block::EMPTY
      ensure
        @response_budget.release(connection_key, reserved) if reserved && reserved > 0
      end

      #: () -> String
      def connection_key
        @connection_key ||= @response_budget.client_key(@peer_address, EMPTY_FIELDS, @tls_verified, @proxy_protocol)
      end
    end
  end
end
