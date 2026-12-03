require_relative "tana/version"
require_relative "tana/server"

module Tana
  DEFAULT_CONFIG_PATH = "config/tana.rb".freeze

  class Server
    class Config
      # Execution mode for CRuby deployments: :threaded (default) or :reactor.
      def mode
        @reactor ? :reactor : :threaded
      end

      def mode=(value)
        case value.to_s
        when "reactor"
          @reactor = true
        when "threaded"
          @reactor = false
        else
          raise ArgumentError, "unknown Tana mode #{value.inspect} (expected :threaded or :reactor)"
        end
      end

      # Reactor I/O selector: :auto (default; uses io-event if installed,
      # else pure-Ruby IO.select), :select, or :io_event.
      def selector
        @selector || :auto
      end

      def selector=(value)
        case value.to_s
        when "auto"
          @selector = :auto
        when "select"
          @selector = :select
        when "io_event"
          @selector = :io_event
        else
          raise ArgumentError, "unknown Tana selector #{value.inspect} (expected :auto, :select or :io_event)"
        end
      end
    end
  end

  def self.config
    @config ||= Server::Config.new
  end

  def self.configure
    yield config if block_given?
    config
  end

  def self.reset_config!
    @config = nil
  end

  # Loads an explicit config file, or config/tana.rb if present.
  # Returns true when a file was loaded.
  def self.load_config(path = nil)
    if path
      load(File.expand_path(path))
      true
    elsif File.file?(DEFAULT_CONFIG_PATH)
      load(File.expand_path(DEFAULT_CONFIG_PATH))
      true
    else
      false
    end
  end
end
