module Tana
  module CLI
    # Loads a Rack config file (config.ru) for `tana serve` and wraps
    # the Rack app in Tana::Rack::Adapter. The rack gem is required
    # here alone.
    module Rackup
      # The native app for the config file, or nil with a message on
      # $stderr when the rack gem is not installed. lint wraps the Rack
      # app in Rack::Lint.
      def self.app(file, lint)
        begin
          require "rack"
          require "rack/lint" if lint
        rescue LoadError => e
          $stderr.write(
            "tana: #{file} is a Rack config file, and the rack gem did not load (#{e.message}). " \
            "Add gem \"rack\" to the Gemfile.\n",
          )
          return nil
        end
        require "tana/rack"
        app = ::Rack::Builder.parse_file(File.expand_path(file))
        # Rack 3.0 returns the app and the options of the file.
        app = app[0] if app.is_a?(Array)
        app = ::Rack::Lint.new(app) if lint
        Tana::Rack::Adapter.new(app)
      end
    end
  end
end
