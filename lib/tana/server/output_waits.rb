module Tana
  class Server
    # App threads that wait for a client to take output, by client address.
    # With requests in the queue, an address above its share of the threads
    # loses the responses that its client reads slowly.
    class OutputWaits
      # Bytes per blocked second below which a client is slow.
      SLOW_RATE = 65_536
      # The longest wait between two checks.
      SLICE = 1.0

      # @rbs @counts: Hash[String, Integer]

      #: (Pool, Integer) -> void
      def initialize(pool, max_threads)
        @pool = pool
        @share = max_threads < 8 ? 1 : max_threads / 4
        @mutex = Mutex.new
        @counts = {}
      end

      #: (String) -> void
      def enter(key)
        @mutex.synchronize { @counts[key] = @counts.fetch(key, 0) + 1 }
        nil
      end

      #: (String) -> void
      def leave(key)
        @mutex.synchronize do
          count = @counts.fetch(key) - 1
          count == 0 ? @counts.delete(key) : @counts[key] = count
        end
        nil
      end

      # Called between enter and leave. An address that has used up its
      # response budget gets no time to show its rate.
      #: (String, Float, Integer, ?bool) -> bool
      def shed?(key, blocked_seconds, bytes, exhausted = false)
        return false if !exhausted && (blocked_seconds < SLICE || bytes >= blocked_seconds * SLOW_RATE)
        return false unless @mutex.synchronize { @counts.fetch(key, 0) > @share }

        @pool.queued > 0
      end
    end
  end
end
