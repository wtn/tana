require "tana/server/body_budget"

module Tana
  class Server
    class SpoolBudget < BodyBudget
      #: (Config) -> void
      def initialize(config)
        super(config, config.max_spooled_body_bytes, config.max_spooled_body_bytes_per_address)
      end
    end
  end
end
