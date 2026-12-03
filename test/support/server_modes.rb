require "tana/server/reactor"

module ServerModes
  MODES = [:threaded, :select, :io_event].freeze

  def build_server(mode, config, app)
    if mode == :threaded
      server = Tana::Server.new(app, config)
      Tana::Server::HTTP1.enable(server) if config.http1
      return server
    end

    if mode == :io_event
      begin
        require "io/event"
      rescue LoadError
        skip "enable the io_event group with BUNDLE_WITH=io_event"
      end
    end
    config.selector = mode
    Tana::Server::Reactor.new(app, config)
  end
end
