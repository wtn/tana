require "tana/server/body_budget"

module Tana
  class Server
    # The listener or server serializes access.
    class AddressSlots
      def initialize
        @counts = {}
      end

      def take(key, limit)
        return true if limit <= 0 || key.nil? || key.empty?

        count = @counts.fetch(key, 0)
        return false if count >= limit

        @counts[key] = count + 1
        true
      end

      def release(key)
        count = @counts[key]
        return unless count

        if count == 1
          @counts.delete(key)
        else
          @counts[key] = count - 1
        end
        nil
      end
    end
  end
end
