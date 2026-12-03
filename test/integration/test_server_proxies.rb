require "support/server_helper"
require "digest/sha1"
require "open3"
require "zlib"
require "tana/server/static"
require "tana/websocket"
require "tana/websocket/decoder"

# The server behind HAProxy and behind nginx, with curl as the client
# over HTTP/1.1 and over HTTP/2. Skipped where a tool is not installed.
class TestServerProxies < Minitest::Test
  include ServerTest

  HAPROXY = ENV.fetch("HAPROXY", "haproxy")
  NGINX = ENV.fetch("NGINX", "nginx")
  # Homebrew installs caddy outside the default PATH.
  CADDY = ENV.fetch("CADDY") { File.executable?("/opt/homebrew/opt/caddy/bin/caddy") ? "/opt/homebrew/opt/caddy/bin/caddy" : "caddy" }
  CLIENTS = { "HTTP/1.1" => "--http1.1", "HTTP/2" => "--http2-prior-knowledge" }.freeze

  def installed?(*command)
    system(*command, out: File::NULL, err: File::NULL)
  rescue SystemCallError
    false
  end

  # True in TestServerProxiesTCP: the proxy connects to the TCP
  # listener of Tana.
  def tcp?
    false
  end

  # The address the proxy listens on, and the address of the TCP
  # listener of Tana.
  def loopback
    "127.0.0.1"
  end

  # The address as a URL and a proxy config write it.
  def bracketed
    loopback.include?(":") ? "[#{loopback}]" : loopback
  end

  # A UNIX socket peer is trusted as a proxy, and for the TCP listener
  # the address of the proxy is.
  def start_backend(field = Tana::Server::Proxy::FORWARDED)
    start_server(@asset_app || App.new, tcp: tcp? ? loopback : false, websocket: true) do |config|
      config.proxy = Tana::Server::Proxy.new(field, tcp? ? [loopback] : [], unix: true)
      config.health_path = "/up"
    end
  end

  # host adds a Host header to the HTTP check. Without it the check
  # has no :authority and no host, which Tana accepts for the health
  # path.
  EXAMPLES = File.expand_path("../../examples", __dir__)

  # A config file of examples/ with the addresses, the socket path and
  # the settings of the test put in. Each key has to be in the file,
  # and each occurrence is replaced.
  def example(name, replacements)
    text = File.read(File.join(EXAMPLES, name))
    replacements.each do |from, to|
      raise "examples/#{name} has no #{from.inspect}" unless text.include?(from)

      text = text.gsub(from) { to }
    end
    text
  end

  def start_haproxy(host: true)
    skip "haproxy is not installed" unless installed?(HAPROXY, "-v")
    skip "curl is not installed" unless installed?("curl", "--version")

    start_backend
    @port = free_port
    config = example(
      "haproxy.cfg",
      "defaults\n" => "global\n  nbthread 1\n\ndefaults\n",
      "bind 127.0.0.1:8080" => "bind #{bracketed}:#{@port}",
      "unix@/run/tana/tana.sock proto h2 check check-proto h2" => "#{tcp? ? "#{bracketed}:#{@tcp_port}" : "unix@#{@path}"} proto h2 check check-proto h2 inter 100ms fall 2 rise 1",
      " hdr host localhost" => host ? " hdr host localhost" : "",
    )
    File.write(File.join(@dir, "haproxy.cfg"), config)
    @proxy = Process.spawn(HAPROXY, "-db", "-f", File.join(@dir, "haproxy.cfg"), out: File::NULL, err: ENV["TANA_PROXY_LOG"] || File::NULL)
    wait_for_port
  end

  def start_nginx
    skip "nginx is not installed" unless installed?(NGINX, "-v")
    skip "curl is not installed" unless installed?("curl", "--version")

    start_backend
    @port = free_port
    # The test adds the temp paths under the test directory and a
    # location that forwards the Upgrade and Connection fields.
    upgrade = <<~CONF.gsub(/^(?=.)/, "    ")
      location /upgrade/ {
        proxy_pass http://tana/;
        proxy_http_version 2;
        proxy_set_header Host $http_host;
        proxy_set_header Upgrade $http_upgrade;
        proxy_set_header Connection "upgrade";
      }
    CONF
    paths = %w[client_body proxy fastcgi uwsgi scgi].map { |name| "  #{name}_temp_path #{name};\n" }.join
    config = example(
      "nginx.conf",
      "worker_processes auto;\n" => "daemon off;\nworker_processes 1;\npid nginx.pid;\nerror_log stderr crit;\n",
      "http {\n" => "http {\n  access_log off;\n#{paths}",
      "server unix:/run/tana/tana.sock;" => tcp? ? "server #{bracketed}:#{@tcp_port};" : "server unix:#{@path};",
      "listen 127.0.0.1:8080;" => "listen #{bracketed}:#{@port};",
      "      proxy_read_timeout 60s;\n    }\n" => "      proxy_read_timeout 60s;\n    }\n#{upgrade}",
    )
    File.write(File.join(@dir, "nginx.conf"), config)
    @proxy = Process.spawn(NGINX, "-p", @dir, "-c", "nginx.conf", out: File::NULL, err: File::NULL)
    wait_for_port
  end

  # Caddy with a cleartext HTTP/2 (h2c) upstream on the UNIX socket.
  # Caddy appends the client address to X-Forwarded-For and sends no
  # Forwarded field. Its data and config directories are under the
  # test directory, and the admin endpoint is off.
  def start_caddy
    skip "caddy is not installed" unless installed?(CADDY, "version")
    skip "curl is not installed" unless installed?("curl", "--version")

    start_backend(Tana::Server::Proxy::X_FORWARDED_FOR)
    @port = free_port
    config = example(
      "Caddyfile",
      "{\n\tservers {\n" => "{\n\tadmin off\n\tauto_https off\n\tpersist_config off\n\tstorage file_system #{@dir}/caddy-storage\n\tservers {\n",
      "reverse_proxy unix//run/tana/tana.sock\n" => tcp? ? "reverse_proxy #{bracketed}:#{@tcp_port}\n" : "reverse_proxy unix/#{@path}\n",
      "http://127.0.0.1:8080 {" => "http://#{bracketed}:#{@port} {",
      "reverse_proxy unix//run/tana/tana.sock {" => tcp? ? "reverse_proxy #{bracketed}:#{@tcp_port} {" : "reverse_proxy unix/#{@path} {",
    )
    File.write(File.join(@dir, "Caddyfile"), config)
    env = { "XDG_DATA_HOME" => File.join(@dir, "caddy-data"), "XDG_CONFIG_HOME" => File.join(@dir, "caddy-config"), "HOME" => File.join(@dir, "caddy-home") }
    @proxy = Process.spawn(env, CADDY, "run", "--config", File.join(@dir, "Caddyfile"), "--adapter", "caddyfile", out: File::NULL, err: File::NULL)
    wait_for_port
  end

  def wait_for_port
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 5
    loop do
      TCPSocket.new(loopback, @port).close
      return
    rescue SystemCallError
      raise "the proxy did not start" if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline

      sleep 0.02
    end
  end

  def teardown
    if @proxy
      Process.kill("TERM", @proxy)
      Process.wait(@proxy)
    end
    super
  end

  # The status, the response head and the body of one curl request.
  def curl(flag, path, *options)
    head = File.join(@dir, "head.txt")
    command = ["curl", "-sS", flag, "--max-time", "20", "-D", head, "-o", "-", *options, "http://#{bracketed}:#{@port}#{path}"]
    body, error, = Open3.capture3(*command, binmode: true)
    lines = File.exist?(head) ? File.read(head).lines.map(&:chomp) : []
    # The last head, after a 100 or 103 head.
    lines = lines.drop(lines.rindex { |line| line.start_with?("HTTP/") } || 0)
    status = lines[0].to_s.split[1].to_i
    fields = lines.drop(1).filter_map { |line| line.split(": ", 2) if line.include?(": ") }.to_h { |name, value| [name.downcase, value] }
    [status, fields, body, error]
  end

  def exercise(proxy)
    CLIENTS.each do |name, flag|
      label = "#{proxy}, #{name} client"

      status, fields, body, = curl(flag, "/")
      assert_equal [200, "hello", "text/plain"], [status, body, fields["content-type"]], label

      status, fields, body, = curl(flag, "/echo", "-H", "content-type: application/json", "--data-binary", '{"a":1}')
      assert_equal [200, '{"a":1}', "7", loopback], [status, body, fields["x-length"], fields["x-address"]], label

      upload = File.join(@dir, "upload.bin")
      File.binwrite(upload, "u" * 3_000_000)
      status, _, body, = curl(flag, "/count", "--data-binary", "@#{upload}")
      assert_equal [200, "3000000 3000000"], [status, body], label

      status, fields, body, = curl(flag, "/big?2000000")
      assert_equal [200, 2_000_000, "2000000"], [status, body.bytesize, fields["content-length"]], label

      status, _, body, = curl(flag, "/stream")
      assert_equal [200, "chunk 0\nchunk 1\nchunk 2\n"], [status, body], label

      status, fields, = curl(flag, "/", "--head")
      assert_equal [200, "5"], [status, fields["content-length"]], label

      status, = curl(flag, "/raise")
      assert_equal 500, status, label
      assert_equal "app: app failure", @errors.pop

      status, = curl(flag, "/", "-H", "x_under: 1")
      assert_includes [200, 400], status, label
    end
    assert_empty @errors
  end

  # HAProxy checks the health path over HTTP/2.
  # 20 requests from 20 curl processes, one after the other: the count
  # of connections the proxy opened to Tana. HAProxy and nginx keep the
  # connection of a request for the next request; the health check of
  # HAProxy opens a connection per check.
  def test_connection_reuse_of_each_proxy
    counts = {}
    [:start_haproxy, :start_nginx, :start_caddy].each do |start|
      next if start == :start_caddy && !installed?(CADDY, "version")

      send(start)
      before = @server.counters.connections_total
      20.times { assert_equal 200, curl("--http1.1", "/")[0] }
      counts[start] = @server.counters.connections_total - before
      teardown
      @proxy = @server = @dir = @clients = nil
    end
    puts "\n  connections to Tana for 20 requests (#{tcp? ? "TCP" : "UNIX socket"}): #{counts.inspect}" if ENV["TANA_TEST_VERBOSE"]
    counts.each_value { |count| assert_operator count, :>=, 1 }
    assert_operator counts[:start_nginx], :<=, 20
  end

  def test_behind_haproxy
    start_haproxy
    exercise("HAProxy")

    # The check interval is 100 ms, and the exercise can finish sooner
    # than 3 checks.
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 5
    sleep 0.05 while @server.counters.event("health") < 3 && Process.clock_gettime(Process::CLOCK_MONOTONIC) < deadline
    assert_operator @server.counters.event("health"), :>=, 3
  end

  def test_behind_caddy
    start_caddy
    exercise("Caddy")
  end

  # The stock check line of HAProxy, with no hdr host.
  def test_haproxy_check_with_no_host_header
    start_haproxy(host: false)
    sleep 0.5
    status, _, body, = curl("--http1.1", "/")

    assert_equal [200, "hello"], [status, body]
    assert_operator @server.counters.event("health"), :>=, 1
    assert_equal 0, @server.counters.event("refused.request")
  end

  def test_behind_nginx
    start_nginx
    exercise("nginx")
  end

  def check_asset_revalidation
    Dir.mktmpdir("tana-assets") do |root|
      css = "body { color: navy; }\n"
      # A Brotli stream containing one uncompressed block.
      br = "\x8f\x0a\x80".b + css + "\x03"
      gzip = Zlib.gzip(css)
      File.binwrite(File.join(root, "app.css"), css)
      File.binwrite(File.join(root, "app.css.gz"), gzip)
      File.binwrite(File.join(root, "app.css.br"), br)
      @asset_app = Tana::Server::Static.new(App.new, root: root, precompressed: true)
      yield

      CLIENTS.each_value do |flag|
        tags = {}
        { "identity" => css, "gzip" => gzip, "br" => br }.each do |encoding, bytes|
          args = [flag, "/app.css", "-H", "Accept-Encoding: #{encoding}"]
          status, fields, body, error = curl(*args)
          assert_equal [200, bytes], [status, body], error
          assert_equal encoding, fields.fetch("content-encoding", "identity")
          assert_equal "accept-encoding", fields.fetch("vary").downcase
          assert_nil fields["cache-control"]
          tags[encoding] = fields.fetch("etag")
          { "If-None-Match" => "etag", "If-Modified-Since" => "last-modified" }.each do |condition, field|
            status, cached, body, error = curl(*args, "-H", "#{condition}: #{fields.fetch(field)}")
            assert_equal [304, ""], [status, body], error
            assert_equal fields["etag"], cached["etag"]
            assert_equal "accept-encoding", cached.fetch("vary").downcase
            assert_nil cached["cache-control"]
          end
          next if encoding == "identity"

          status, _, body, error = curl(*args, "-H", "If-None-Match: #{tags.fetch("identity")}")
          assert_equal [200, bytes], [status, body], error
        end
        assert_equal 3, tags.values.uniq.size
      end
    end
  end

  def test_asset_revalidation_through_nginx
    check_asset_revalidation { start_nginx }
  end

  def test_asset_revalidation_through_haproxy
    check_asset_revalidation { start_haproxy }
  end

  def test_asset_revalidation_through_caddy
    check_asset_revalidation { start_caddy }
  end

  def test_parallel_requests_behind_each_proxy
    [:start_haproxy, :start_nginx].each do |start|
      send(start)
      urls = Array.new(8) { |i| "http://127.0.0.1:#{@port}/echo?#{i}" }
      output, = Open3.capture2("curl", "-sS", "--parallel", "--http2-prior-knowledge", "--max-time", "20", "--data-binary", "x" * 2000, "-w", "%{http_code} ", "-o", File::NULL, *urls.flat_map { |url| [url, "-o", File::NULL] }.tap(&:pop).tap(&:pop))

      assert_equal ["200"] * 8, output.split, start.to_s
      teardown
      @proxy = @server = @dir = nil
    end
  end
  # An HTTP/1.1 WebSocket handshake (RFC 6455 4.1) to the proxy.
  # Returns the socket, the status line and the fields of the answer.
  def handshake(path)
    socket = TCPSocket.new("127.0.0.1", @port)
    key = ["tana-test-key-16"].pack("m0")
    socket.write(
      "GET #{path} HTTP/1.1\r\nHost: 127.0.0.1:#{@port}\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n" \
      "Sec-WebSocket-Key: #{key}\r\nSec-WebSocket-Version: 13\r\nOrigin: http://127.0.0.1:#{@port}\r\n\r\n",
    )
    head = "".b
    begin
      head << socket.readpartial(4096) until head.include?("\r\n\r\n")
    rescue EOFError
      # The proxy closed the connection with no answer.
      return [socket, "", {}, "".b, key]
    end
    lines, rest = head.split("\r\n\r\n", 2)
    lines = lines.split("\r\n")
    fields = lines.drop(1).to_h { |line| line.split(": ", 2).then { |name, value| [name.downcase, value] } }
    [socket, lines[0], fields, rest.to_s.b, key]
  end

  def websocket_frame(opcode, payload)
    Tana::WebSocket.append_masked("".b, opcode, payload, true, "\x37\xfa\x21\x3d".b)
  end

  # The next event of the server frames: [event, payload] or
  # [:close, code].
  def websocket_event(socket, decoder)
    loop do
      event = decoder.next_event
      return [:close, decoder.close_code] if event == Tana::WebSocket::Decoder::CLOSE_FRAME
      return [event, decoder.payload] if event != Tana::WebSocket::Decoder::NONE

      decoder.feed(socket.readpartial(65_536))
    end
  end

  # A WebSocket session through the proxy that is running: the 101,
  # text, a 200000-byte binary message, Ping, Close, then a plain
  # request.
  def websocket_session
    socket, status, fields, rest, key = handshake("/cable")

    assert_equal "HTTP/1.1 101 Switching Protocols", status
    assert_equal "websocket", fields["upgrade"].downcase
    assert_equal [Digest::SHA1.digest("#{key}258EAFA5-E914-47DA-95CA-C5AB0DC85B11")].pack("m0"), fields["sec-websocket-accept"]
    assert_equal "tana-tunnel", @app.seen.pop
    decoder = Tana::WebSocket::Decoder.new(16_777_216, false)
    decoder.feed(rest)
    socket.write(websocket_frame(Tana::WebSocket::TEXT, "café"))

    assert_equal [Tana::WebSocket::Decoder::TEXT_MESSAGE, "echo café"], websocket_event(socket, decoder)
    payload = Random.new(7).bytes(200_000)
    socket.write(websocket_frame(Tana::WebSocket::BINARY, payload))

    assert_equal [Tana::WebSocket::Decoder::BINARY_MESSAGE, payload], websocket_event(socket, decoder)
    socket.write(websocket_frame(Tana::WebSocket::PING, "p"))

    assert_equal [Tana::WebSocket::Decoder::PONG_FRAME, "p"], websocket_event(socket, decoder)
    socket.write(websocket_frame(Tana::WebSocket::CLOSE, "\x03\xe8".b))

    assert_equal [:close, 1000], websocket_event(socket, decoder)
    assert_equal "1000 ", @app.seen.pop
    status, _, body, = curl("--http1.1", "/")
    assert_equal [200, "hello"], [status, body]
  ensure
    socket&.close
  end

  # HAProxy turns the HTTP/1.1 upgrade into an extended CONNECT
  # request on the HTTP/2 connection to Tana (RFC 8441), and answers
  # the client with 101 and sec-websocket-accept.
  def test_websocket_through_haproxy
    start_haproxy
    websocket_session
  end

  # nginx and Caddy send the WebSocket path of the example configs to
  # Tana over HTTP/1.1, on the socket of the HTTP/2 requests.
  def test_websocket_through_nginx_to_the_websocket_listener
    start_nginx
    websocket_session
  end

  def test_websocket_through_caddy_to_the_websocket_listener
    start_caddy
    websocket_session
  end

  # On a path that goes to the HTTP/2 upstream:
  # Caddy 2.11.9 does not turn an HTTP/1.1 WebSocket upgrade into an
  # extended CONNECT request for an HTTP/2 (h2c) upstream: it answers
  # 502 ("http2: invalid Upgrade request header" in its log), and
  # nothing reaches Tana.
  def test_websocket_through_caddy_is_a_502
    start_caddy
    socket, status, fields, = handshake("/thread")

    assert_equal "HTTP/1.1 502 Bad Gateway", status
    assert_nil fields["sec-websocket-accept"]
    assert_equal 0, @server.counters.event("dispatch.tunnel")
    assert_equal 0, @server.counters.requests_total
    status, _, body, = curl("--http1.1", "/")
    assert_equal [200, "hello"], [status, body]
  ensure
    socket&.close
  end

  # An extended CONNECT request from an HTTP/2 client: Caddy resets
  # the stream with PROTOCOL_ERROR, and nothing reaches Tana.
  def test_extended_connect_to_caddy_is_reset
    start_caddy
    one = Tana::Client.tcp("127.0.0.1", @port, timeout: 3.0)
    one.start
    pairs = [[":method", "CONNECT"], [":scheme", "http"], [":authority", "127.0.0.1:#{@port}"], [":path", "/cable"],
             [":protocol", "websocket"], ["sec-websocket-version", "13"]]
    one.send_headers(1, pairs, false)
    response = Tana::Client::Response.new
    one.send(:read_stream_frame, 1, response) until response.status != 0 || response.reset_code >= 0

    assert_equal [0, Frame::PROTOCOL_ERROR], [response.status, response.reset_code]
    assert_equal 0, @server.counters.event("dispatch.tunnel")
  ensure
    begin
      one&.close
    rescue IOError
      nil
    end
  end

  # nginx 1.31.10 has no extended CONNECT to an HTTP/2 upstream. With
  # the default fields nginx forwards the handshake as a GET request,
  # and the app answers as for a GET.
  def test_websocket_through_nginx_is_a_get_request
    start_nginx
    socket, status, fields, = handshake("/thread")

    assert_equal "HTTP/1.1 200 OK", status
    assert_nil fields["sec-websocket-accept"]
    assert_nil fields["upgrade"]
  ensure
    socket&.close
  end

  # With the Upgrade and Connection fields passed on, nginx sends
  # connection-specific fields in the HTTP/2 request. Tana refuses the
  # request (RFC 9113 8.2.2), and nginx 1.31.10 closes the connection
  # of the client with no answer.
  def test_websocket_through_nginx_with_upgrade_fields_is_refused
    start_nginx
    socket, status, fields, = handshake("/upgrade/cable")

    assert_equal "", status
    assert_empty fields
    20.times { break if @server.counters.event("refused.request") > 0; sleep(0.01) }
    assert_equal 1, @server.counters.event("refused.request")
    assert_equal 0, @server.counters.event("dispatch.tunnel")
  ensure
    socket&.close
  end

  CHROME = ENV.fetch("CHROME", "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome")

  # Headless Chrome opens a WebSocket with permessage-deflate through
  # the proxy that is running, and the page reports what it saw.
  def chrome_session(expected = "report open chat permessage-deflate; server_no_context_takeover; client_no_context_takeover|echo hi|long|binary 0,255,254|closed 1000 true")
    profile = File.join(@dir, "chrome-profile")
    chrome = Process.spawn(
      CHROME, "--headless=new", "--disable-gpu", "--no-first-run", "--disable-background-networking",
      "--user-data-dir=#{profile}", "http://127.0.0.1:#{@port}/ws-page",
      out: File::NULL, err: File::NULL, pgroup: true,
    )
    report = nil
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 20
    while report.nil? && Process.clock_gettime(Process::CLOCK_MONOTONIC) < deadline
      entry = @app.seen.pop(timeout: 0.2)
      report = entry if entry.to_s.start_with?("report ")
    end

    assert_equal expected, report
  ensure
    if chrome
      begin
        Process.kill("KILL", -chrome)
      rescue Errno::ESRCH, Errno::EPERM
        nil
      end
      Process.wait(chrome)
    end
  end

  def test_websocket_of_chrome_through_haproxy
    skip "Chrome is not installed" unless File.executable?(CHROME)

    start_haproxy
    chrome_session
  end

  # The page behind nginx and behind Caddy: the WebSocket of the page
  # goes to the WebSocket listener.
  def test_websocket_of_chrome_through_nginx
    skip "Chrome is not installed" unless File.executable?(CHROME)

    start_nginx
    chrome_session
  end

  def test_websocket_of_chrome_through_caddy
    skip "Chrome is not installed" unless File.executable?(CHROME)

    start_caddy
    chrome_session
  end

end

# The same tests with the proxy connected to the TCP listener of Tana.
class TestServerProxiesTCP < TestServerProxies
  def tcp?
    true
  end
end

# The plain-request tests with IPv6 on both hops: curl to the proxy on
# ::1 and the proxy to the TCP listener of Tana on ::1.
class TestServerProxiesIPv6 < TestServerProxies
  def self.runnable_methods
    super.grep(/\Atest_behind_/)
  end

  def setup
    TCPServer.new("::1", 0).close
  rescue SystemCallError, SocketError
    skip "the machine has no IPv6 loopback address"
  end

  def tcp?
    true
  end

  def loopback
    "::1"
  end
end
