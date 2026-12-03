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

          @server.counters.count("writer.started")
          @writer = Thread.new { write_loop }
        else
          @output_ready.signal
        end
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
        begin
          output = nil
          @mutex.synchronize do
            if @http2
              @want_write = false
              if @pending.empty?
                output = @engine.take_output
                output_taken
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
          else
            @pending = output.byteslice(written, output.bytesize - written)
            @mutex.synchronize { kick_writer }
          end
        rescue IOError, SystemCallError
          failed = true
        ensure
          @write_lock.unlock
        end
        finish if failed
      end

      #: () -> void
      def write_loop
        while true
          http2 = false
          detached = false
          dead = false
          stop = false
          @mutex.synchronize do
            @output_ready.wait(@mutex) until @writer_kick || @dead || @stop_writer
            @writer_kick = false
            http2 = @http2
            detached = @detached
            dead = @dead
            stop = @stop_writer
          end
          break if detached || (!http2 && (dead || stop))
          next unless http2

          drain_output(stop && !@draining ? @config.linger_timeout : @config.write_timeout)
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
        @write_lock.synchronize do
          unless @pending.empty?
            write_all(@pending, timeout)
            @pending = HTTP2::HPACK::Block::EMPTY
          end
          output = @mutex.synchronize do
            taken = @engine.take_output
            output_taken
            taken
          end
          write_all(output, timeout) if output.bytesize > 0
        end
      end

      # Writes bytes using non-blocking writes with a deadline of timeout
      # seconds per forward progress.
      #: (String, Float) -> void
      def write_all(bytes, timeout)
        total = bytes.bytesize
        offset = 0
        min_step = @config.min_body_rate > 0 ? @config.min_body_rate : 1
        last_mark = 0
        deadline = now + timeout
        while offset < total
          piece = offset == 0 ? bytes : bytes.byteslice(offset, total - offset)
          result = @io.write_nonblock(piece, exception: false)
          if result == :wait_writable || result == :wait_readable
            raise IOError, "connection closed" if dead?

            left = deadline - now
            if left <= 0.0
              @server.counters.count("timeout.write", @id)
              raise IOError, "write timed out after #{timeout} seconds"
            end
            wait = left < 1.0 ? left : 1.0
            ready = result == :wait_readable ? @io.wait_readable(wait) : @io.wait_writable(wait)
            raise IOError, "connection closed" if dead?
            if !ready && now >= deadline
              @server.counters.count("timeout.write", @id)
              raise IOError, "write timed out after #{timeout} seconds"
            end
          else
            offset += result
            if offset - last_mark >= min_step
              last_mark = offset
              deadline = now + timeout
            end
          end
        end
      end
    end
  end
end
