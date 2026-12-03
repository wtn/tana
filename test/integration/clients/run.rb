require "async/http/client"
require "async/http/endpoint"
require "async/websocket/client"
require "digest"
require "em-http-request"
require "faraday"
require "json"
require "net/http"
require "open3"
require "openssl"

BASE, FRAMEWORK = ARGV
CA = File.expand_path("ca.pem")
TLS = BASE.start_with?("https:")
RESULTS = {}

def exercise(name)
  headers = { "x-token" => name, "cookie" => "theme=dark" }
  paths = ["/items/7?q=caf%C3%A9+au+lait", "/items", "/stream", "/missing", "/items/8"]
  paths.concat(%w[/metal/9 /live]) if FRAMEWORK == "rails"
  RESULTS[name] = paths.map do |path|
    if path == "/items"
      body = JSON.generate(title: "résumé" * 20_000)
      status, protocol, scheme, bytes = yield(:post, path, headers.merge("content-type" => "application/json"), body)
    else
      status, protocol, scheme, bytes = yield(:get, path, headers.dup, nil)
    end
    value = case path
    when "/stream" then Digest::SHA256.hexdigest(bytes)
    when "/missing" then nil
    when "/metal/9", "/live" then bytes
    else JSON.parse(bytes)
    end
    [status, protocol, scheme, value]
  rescue StandardError => e
    break "#{path} #{e.class} #{e.message[0, 300]} #{e.backtrace.first}"
  end
end

def net_http
  uri = URI(BASE)
  http = Net::HTTP.new(uri.host, uri.port, nil)
  http.open_timeout = http.read_timeout = 5
  http.max_retries = 0
  if TLS
    http.use_ssl = true
    http.ca_file = CA
  end
  http.start do
    exercise("net_http") do |method, path, headers, body|
      response = http.send_request(method.to_s.upcase, path, body, headers)
      [response.code.to_i, response["x-protocol"], response["x-scheme"], response.body]
    end
  end
end

def faraday
  connection = Faraday.new(url: BASE, ssl: { ca_file: CA }, request: { timeout: 5 }) do |builder|
    builder.adapter :net_http
  end
  exercise("faraday") do |method, path, headers, body|
    response = connection.run_request(method, path, body, headers)
    [response.status, response.headers["x-protocol"], response.headers["x-scheme"], response.body]
  end
ensure
  connection&.close
end

def curl(version)
  flag = version == "h1" ? "--http1.1" : (TLS ? "--http2" : "--http2-prior-knowledge")
  exercise("curl_#{version}") do |_, path, headers, body|
    args = ["curl", "-q", "-sS", "--max-time", "5", flag, "--dump-header", "headers"]
    args.concat(["--cacert", CA]) if TLS
    headers.each { |key, value| args.concat(["-H", "#{key}: #{value}"]) }
    args.concat(["--data-binary", "@-"]) if body
    output, error, status = Open3.capture3(*args, BASE + path, stdin_data: body.to_s)
    raise error unless status.success?

    lines = File.binread("headers").split("\r\n\r\n").last.split("\r\n")
    code = lines.shift.split[1].to_i
    fields = lines.to_h { |line| line.downcase.split(": ", 2) }
    [code, fields.fetch("x-protocol").upcase, fields["x-scheme"], output]
  end
end

def echo(socket, text)
  socket.write(text)
  socket.flush
  socket.read.to_str
end

def async_http(version)
  protocol = version == "h1" ? Async::HTTP::Protocol::HTTP1 : Async::HTTP::Protocol::HTTP2
  context = OpenSSL::SSL::SSLContext.new
  context.set_params(ca_file: CA, verify_mode: OpenSSL::SSL::VERIFY_PEER, verify_hostname: true)
  context.alpn_protocols = [version == "h1" ? "http/1.1" : "h2"]
  endpoint = Async::HTTP::Endpoint.parse(BASE, protocol: protocol, ssl_context: context)
  Sync do |task|
    client = Async::HTTP::Client.new(endpoint, retries: 0, limit: 1)
    socket = nil
    exercise("async_#{version}") do |method, path, headers, body|
      task.with_timeout(5) do
        if version == "h2" && path == "/items"
          websocket = Async::WebSocket::Client.new(client, mask: true)
          socket = websocket.connect(endpoint.authority, "/echo", extensions: nil)
          RESULTS["websocket"] = [echo(socket, "before")]
        end
        response = body ? client.post(path, headers, body) : client.get(path, headers)
        [response.status, response.headers["x-protocol"].first, response.headers["x-scheme"].first, response.read]
      ensure
        response&.close
      end
    end
    task.with_timeout(5) { RESULTS["websocket"] << echo(socket, "after") } if RESULTS["websocket"]
  ensure
    socket&.close
    client&.close
  end
end

def event_machine
  exercise("event_machine") do |method, path, headers, body|
    result = nil
    EM.run do
      request = EM::HttpRequest.new(BASE + path, tls: { verify_peer: true }, inactivity_timeout: 5)
      response = request.public_send(method, head: headers, body: body)
      response.callback do
        fields = response.response_header
        result = [fields.status, fields["X_PROTOCOL"], fields["X_SCHEME"], response.response]
        EM.stop
      end
      response.errback do
        result = response.error
        EM.stop
      end
    end
    raise result.inspect unless result.is_a?(Array)

    result
  end
end

ENV["SSL_CERT_FILE"] = CA
net_http
faraday
%w[h1 h2].each do |version|
  curl(version)
  async_http(version)
end
event_machine
File.write("results.json", JSON.generate(RESULTS))
