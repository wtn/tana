require "tana/server/body_budget"

module Tana
  class Server
    # The limits on a WebSocket message that has begun and not ended: a lowest rate
    # while the server waits for it, as for a request body, and a
    # reservation of its bytes in the body budget of the server. An idle
    # connection between messages has neither.
    class InputLimit
      # Bytes of a message that are not reserved.
      FREE = 65_536

      # A min_body_rate or body_rate_period of 0 turns the rate check off.
      #: (Config, BodyBudget, String) -> void
      def initialize(config, budget, key)
        @rate = config.min_body_rate
        @period = config.body_rate_period
        @budget = budget
        @key = key
        @held = 0
        @open = false
        @waited = 0.0
        @received = 0
      end

      # Reserves for pending bytes of the open message, or releases with
      # none. False when the budget is full.
      #: (Integer) -> bool
      def hold(pending)
        @open = pending > 0
        unless @open
          @waited = 0.0
          @received = 0
        end
        wanted = pending > FREE ? pending - FREE : 0
        if wanted > @held
          return false unless @budget.reserve(@key, wanted - @held)
        elsif wanted < @held
          @budget.release(@key, @held - wanted)
        end
        @held = wanted
        true
      end

      #: (Integer) -> void
      def received(bytes)
        @received += bytes
      end

      # Seconds of waiting up to the next rate check, or -1.0.
      #: () -> Float
      def left
        return -1.0 if !@open || @rate <= 0 || @period <= 0.0

        @period > @waited ? @period - @waited : 0.0
      end

      # Counts a wait. False when the message is below the rate.
      #: (Float) -> bool
      def waited(seconds)
        return true if left < 0.0

        @waited += seconds
        return true if @waited < @period
        return false if @received < @rate * @period

        @waited = 0.0
        @received = 0
        true
      end

      # The app is done with the connection.
      #: () -> void
      def release
        hold(0)
        nil
      end
    end
  end
end
