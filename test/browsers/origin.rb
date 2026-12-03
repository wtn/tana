require "cgi/escape"
require "json"
require "rack"
require "tempfile"
require "support/tls_helper"
require "tana/rack"
require "tana/server/http1"
require "tana/server/reactor"
require "tana/server/tls"
require "tana/server/uploads"
require "tana/websocket/deflate"

class BrowserOrigin
  HOST = "127.0.0.1".freeze
  attr_reader :url, :other

  def initialize(mode, scheme)
    @connections = Queue.new
    @cors = Queue.new
    @asset = Tempfile.new(["tana-browser", ".txt"])
    @asset.write("0123456789")
    @asset.close
    @rack = Tana::Rack::Adapter.new(method(:rack))
    config = Tana::Server::Config.new
    config.goaway_delay = 0.0
    config.access_log = self
    config.access_log_format = :json
    if mode == "reactor"
      @server = Tana::Server::Reactor.new(self, config)
    else
      @server = Tana::Server.new(self, config)
      Tana::Server::HTTP1.enable(@server)
    end
    @url = listen(scheme)
    @other = listen(scheme)
    @server.start
  end

  def stop
    @server.stop(1.0)
  ensure
    @asset.close!
  end

  def log(line)
    entry = JSON.parse(line)
    @connections << entry.fetch("connection") if entry.fetch("target").start_with?("/reuse/")
  end

  def cors_requests
    Array.new(3) { @cors.pop(timeout: 1) }
  end

  def reused_connection?
    ids = Array.new(5) { @connections.pop(timeout: 1) }
    !ids.include?(nil) && ids.uniq.size < ids.size
  end

  def call(request, response)
    path = request.path
    response["cache-control"] = "no-store"
    case path
    when "/"
      response["content-type"] = "text/html; charset=utf-8"
      response.deliver("<!doctype html><title>Tana browser tests</title>")
    when "/asset", "/download"
      filename = path == "/download" ? "digits.txt" : nil
      response.send_file(
        @asset.path,
        request: request,
        filename: filename,
        disposition: filename && "attachment",
      )
    when "/submission"
      form = request.form
      result = JSON.generate([form["title"], form["lines"]])
      response["content-type"] = "text/html; charset=utf-8"
      response.deliver("<!doctype html><output>#{CGI.escapeHTML(result)}</output>")
    when "/events"
      response.sse { |sse| sse.event("first\nsecond", id: "7") }
    when "/stream"
      response["content-type"] = "text/plain"
      20.times do
        response.write("x" * 4096)
        sleep 0.01
      end
    when "/allowed"
      @cors << request.request_method
      response["access-control-allow-origin"] = @url
      response["access-control-allow-headers"] = "X-Tana"
      response.deliver("allowed")
    when "/blocked"
      @cors << request.request_method
      response.deliver("private")
    when %r{\A/reuse/}
      response.deliver("ok")
    when %r{\A/rack/}
      @rack.call(request, response)
    when "/native/socket"
      extension = Tana::WebSocket::Deflate.negotiate(request["sec-websocket-extensions"])
      echo(response.accept_websocket(request, "tana", 4096, extension))
    when "/native/redirect", "/native/seeOther"
      request.body.read_all
      response.status = path.end_with?("redirect") ? 307 : 303
      response["location"] = "/native/echo"
      response.deliver("")
    else
      response["content-type"] = "application/json"
      response.deliver(JSON.generate(native(request, response)))
    end
  end

  private

  def listen(scheme)
    if scheme == "http"
      port = @server.listen_tcp(HOST, 0)
    else
      cert = TLSTest.certificates
      context = Tana::Server::TLS.context(cert[:chain], cert[:key])
      port =
        if @server.is_a?(Tana::Server::Reactor)
          @server.listen_tls(HOST, 0, context)
        else
          Tana::Server::TLS.listen(@server, HOST, 0, context)
        end
    end
    "#{scheme}://#{HOST}:#{port}"
  end

  def echo(socket)
    text = socket.read
    socket.write(text) if text
    socket.close
  end

  def native(request, response)
    case request.path
    when "/native/form"
      form = request.form
      [form["title"], form["value"]]
    when "/native/upload"
      uploads = Tana::Server::Uploads.new
      form = request.form(uploads)
      [form["title"], uploads.filename(0), uploads.file(0).read.bytes]
    when "/native/echo"
      [request.request_method, request.body.read_all]
    when "/native/set"
      response["set-cookie"] = "native=yes; Path=/; HttpOnly; SameSite=Lax"
      true
    when "/native/cookie"
      request.cookies["native"]
    when "/native/caf%C3%A9"
      [request.http_version, request.hop_scheme, request.path, request.query]
    else
      response.status = 404
      nil
    end
  end

  def rack(env)
    request = Rack::Request.new(env)
    headers = { "content-type" => "application/json", "cache-control" => "no-store" }
    value = case request.path
    when "/rack/form"
      request.POST.values_at("title", "value")
    when "/rack/upload"
      upload = request.POST.fetch("upload")
      [request.POST["title"], upload[:filename], upload[:tempfile].read.bytes]
    when "/rack/redirect", "/rack/seeOther"
      request.body.read
      status = request.path.end_with?("redirect") ? 307 : 303
      return [status, { "location" => "/rack/echo" }, []]
    when "/rack/echo"
      [request.request_method, request.body.read]
    when "/rack/set"
      headers["set-cookie"] = "rack=yes; Path=/; HttpOnly; SameSite=Lax"
      true
    when "/rack/cookie"
      request.cookies["rack"]
    when "/rack/socket"
      env.fetch("tana.websocket").accept("tana")
      return [200, {}, method(:echo)]
    when "/rack/caf%C3%A9"
      [env["SERVER_PROTOCOL"], request.scheme, request.path, request.query_string]
    end
    [200, headers, [JSON.generate(value)]]
  ensure
    upload&.fetch(:tempfile)&.close!
  end
end
