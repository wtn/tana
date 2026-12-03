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

      # Counts one event at now. True when the count in the current period
      # is above the limit.
      #: (Float) -> bool
      def hit(now)
        if now - @start >= @period
          @start = now
          @count = 0
        end
        @count += 1
        @count > @limit
      end
    end
  end
end
