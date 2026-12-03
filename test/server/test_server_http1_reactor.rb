require "server/test_server_http1"
require "tana/server/reactor"

# Runs the full HTTP/1.1 server matrix from TestServerHTTP1 against
# Tana::Server::Reactor so threaded and reactor modes stay in parity.
class TestServerHTTP1Reactor < TestServerHTTP1
  # Thread-pool queueing and exhaustion do not apply to the Fiber reactor.
  undef_method :test_queued_request_wakes_when_inline_request_finishes
  undef_method :test_pool_exhaustion_returns_503

  def start_http1(app = HTTP1App.new, &block)
    @http1_app = app
    start_server(app) do |config|
      config.health_path = "/up"
      block&.call(config)
    end
    @server.stop(1.0)
    @server = Tana::Server::Reactor.new(app, @server.config)
    @server.listen_unix(@path)
    @server.start
  end
end
