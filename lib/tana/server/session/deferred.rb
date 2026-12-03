module Tana
  class Server
    # DeferredResponses for the threaded session: the reader and the writer
    # send the responses with no app thread.
    class Session
      # Seconds an app thread waits for the client before it gives up a
      # complete response.
      DEFER_AFTER = 0.05

      private

      #: (Transport) -> bool
      def defer?(transport)
        return false if transport.undeferrable

        transport.blocked_seconds >= DEFER_AFTER || @server.pool.queued > 0
      end

      # The writer keeps the time limit.
      #: () -> void
      def output_deferred
        kick_writer
      end

      # With the mutex held.
      #: () -> void
      def output_ended
        @reading_ends = true
        kick_writer
      end

      #: (Transport) -> void
      def stream_ended(transport)
        @finished_streams << transport unless transport.request.nil?
      end

      # Without the mutex: the access log may block.
      #: () -> void
      def report_finished
        while true
          transport = @mutex.synchronize { @finished_streams.shift }
          return if transport.nil?

          @server.stream_finished(@id, transport, transport.request, transport.queue_seconds)
        end
      end
    end
  end
end
