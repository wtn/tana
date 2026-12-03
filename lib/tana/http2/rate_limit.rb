module Tana
  module HTTP2
    # Counts events in a period of seconds. The caller passes the time.
    class RateLimit
      #: (Integer, Float) -> void
      def initialize(limit, period)
        @limit = limit
        @period = period
        @start = 0.0
        @count = 0
      end

      # Counts events or bytes at now. True when the count in the current period
      # is above the limit.
      #: (Float, ?Integer) -> bool
      def hit(now, amount = 1)
        if now - @start >= @period
          @start = now
          @count = 0
        end
        @count += amount
        @count > @limit
      end
    end
  end
end
