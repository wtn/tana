# rack-proof adapters for Tana behind HAProxy and behind nginx. The
# rack-proof repository is not changed: load this file into its
# command with RUBYOPT, from the rack-proof directory:
#
#   RUBYOPT=-r/path/to/tana/test/integration/rack_proof/adapter.rb \
#     bundle exec exe/rack-proof run --server tana-haproxy

require "rbconfig"
require "rack_proof/adapters"

module TanaRackProof
  ROOT = File.expand_path("../../..", __dir__)

  class Adapter
    def initialize(proxy)
      @proxy = proxy
    end

    def name = "tana-#{@proxy}"

    def version
      load File.join(ROOT, "lib/tana/version.rb") unless defined?(Tana::VERSION)
      Tana::VERSION
    end

    def env = {}

    def command(port:, rackup:)
      [RbConfig.ruby, "-I", File.join(ROOT, "lib"), File.join(ROOT, "test/integration/rack_proof/launch.rb"), @proxy, port.to_s, rackup]
    end
  end

  %w[haproxy nginx].each do |proxy|
    RackProof::Adapters.register("tana-#{proxy}") { |_option| Adapter.new(proxy) }
  end
end
