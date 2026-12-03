require "tana/server/body_budget"

module Tana
  class Server
    # The bytes held for clients that do not read. With the budget full, an
    # address that holds little still gets room, and the address that holds
    # the most gives up as many bytes at its next check.
    class ResponseBudget < BodyBudget
      # The part of the limit that such reservations may exceed it by.
      OVERDRAFT = 4

      # @rbs @debts: Hash[String, Integer]

      #: (Config) -> void
      def initialize(config)
        super(config, config.max_buffered_response_bytes, config.max_buffered_response_bytes_per_address)
        @debts = {}
      end

      #: (String, Integer) -> bool
      def reserve(key, bytes)
        return true if bytes <= 0

        @mutex.synchronize do
          total = @addresses.fetch(key, 0) + bytes
          return false if @per_address > 0 && total > @per_address
          return false if bytes > @limit - @used && !displace(total, bytes)

          @addresses[key] = total
          @used += bytes
          true
        end
      end

      #: (String, Integer) -> void
      def release(key, bytes)
        return if bytes <= 0

        @mutex.synchronize do
          remaining = @addresses.fetch(key) - bytes
          if remaining == 0
            @addresses.delete(key)
            @debts.delete(key)
          else
            @addresses[key] = remaining
          end
          @used -= bytes
          @debts.clear if @used <= @limit
        end
        nil
      end

      # True for an address with less than an eighth of its share left.
      #: (String) -> bool
      def exhausted?(key)
        return false if @per_address <= 0

        @mutex.synchronize { @addresses.fetch(key, 0) > @per_address - (@per_address / 8) }
      end

      # True when the holder of a reservation has to give it up.
      #: (String, Integer) -> bool
      def shed?(key, bytes)
        @mutex.synchronize do
          debt = @debts.fetch(key, 0)
          return false if debt <= 0

          debt > bytes ? @debts[key] = debt - bytes : @debts.delete(key)
          true
        end
      end

      private

      # With the mutex held.
      #: (Integer, Integer) -> bool
      def displace(total, bytes)
        return false if @used + bytes > @limit + (@limit / OVERDRAFT)

        heaviest = nil
        most = 0
        @addresses.each do |key, held|
          held -= @debts.fetch(key, 0)
          next unless held > most

          heaviest = key
          most = held
        end
        return false if heaviest.nil? || total * 2 > most

        @debts[heaviest] = @debts.fetch(heaviest, 0) + bytes
        true
      end
    end
  end
end
