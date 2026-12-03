module Tana
  module CLI
    # Loads a Rack config file (config.ru) for `tana serve` and `tana tune`
    # using Tana::Rack::Builder and wraps the app in Tana::Rack::Adapter.
    # The rack gem is not required unless --lint is passed or the config.ru
    # file itself references ::Rack constants.
    module Rackup
      def self.app(file, lint)
        if lint
          begin
            require "rack"
            require "rack/lint"
          rescue LoadError => e
            $stderr.write(
              "tana: --lint requires the rack gem (#{e.message}). " \
              "Add gem \"rack\" to the Gemfile.\n",
            )
            return nil
          end
        elsif rack_available? && !Object.const_defined?(:Rack)
          Object.autoload(:Rack, "rack")
        end
        require "tana/rack"
        app = Tana::Rack::Builder.parse_file(File.expand_path(file))
        app = ::Rack::Lint.new(app) if lint
        Tana::Rack::Adapter.new(app)
      end

      def self.rack_available?
        $LOAD_PATH.any? { |dir| File.file?(File.join(dir, "rack.rb")) } ||
          (defined?(Gem) && !Gem.find_latest_files("rack.rb").empty?)
      rescue StandardError
        false
      end
    end
  end
end
