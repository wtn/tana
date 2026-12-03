require "digest"
require "json"
require "rack/body_proxy"
require "rack/tempfile_reaper"

class Chunks
  def each
    yield "first\n"
    10.times { yield "middle\n" * 1_000 }
    yield "last\n"
  end
end

require_relative "app"

class Probe
  def initialize(app)
    @app = app
  end

  def echo(socket)
    while (message = socket.read)
      socket << message
      socket.flush
    end
  end

  def call(env)
    if env["PATH_INFO"] == "/echo" && (acceptor = env["tana.websocket"])
      acceptor.accept
      return [200, {}, method(:echo)]
    end

    if env["PATH_INFO"] == "/collect"
      GC.start
      return [204, {}, []]
    end

    status, headers, body = @app.call(env)
    headers = headers.merge("x-protocol" => env.fetch("SERVER_PROTOCOL"), "x-scheme" => env.fetch("rack.url_scheme"))
    headers["set-cookie"] = ["a=1; Path=/", "b=2; Path=/"]
    if %w[/uploads /stream].include?(env["PATH_INFO"])
      closed = false
      body = Rack::BodyProxy.new(body) { closed = true }
      env.fetch("rack.response_finished") << lambda do |_, code, _, error|
        state = closed ? "closed" : "open"
        File.write("finished", "#{state} #{error || code}")
      end
    end
    [status, headers, body]
  end
end

use Probe
use Rack::TempfileReaper
run FrameworkApp
