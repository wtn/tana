require "support/server_helper"
require "socket"
require "tana/rack"
require "tana/server/upgrade"
require "tana/websocket"
require "tana/websocket/decoder"
require "tana/websocket/deflate"

# WebSockets over HTTP/1.1 on the listener of the server
# (lib/tana/server/upgrade.rb), with a client that speaks the handshake
# of RFC 6455, and the 426 for another HTTP/1.x request.
class TestServerUpgrade < Minitest::Test
  include TanaTest
  include ServerTest

  WS = Tana::WebSocket
  Decoder = Tana::WebSocket::Decoder
  MASK = "\x37\xfa\x21\x3d".b.freeze
  # RFC 6455 section 1.3.
  SAMPLE_KEY = "dGhlIHNhbXBsZSBub25jZQ==".freeze
  SAMPLE_ACCEPT = "s3pPLMBiTxaQ9kYGzzhZRbK+xOo=".freeze

  # One connection to the listener.
  class Peer
    attr_reader :status, :fields, :body, :head_lines

    def initialize(path)
      @socket = UNIXSocket.new(path)
      @decoder = Decoder.new(16_777_216, false)
      @fields = {}
    end

    def upgrade(target = "/cable", lines = [], key: SAMPLE_KEY)
      request(["GET #{target} HTTP/1.1", "Host: example.test", "Upgrade: websocket", "Connection: Upgrade",
               "Sec-WebSocket-Key: #{key}", "Sec-WebSocket-Version: 13", *lines])
      self
    end

    # Sends the lines as a request head and reads the response head.
    # After a response that is no 101, reads the body to the end.
    def request(lines, extra = "")
      @socket.write("#{lines.join("\r\n")}\r\n\r\n#{extra}")
      head = "".b
      until head.include?("\r\n\r\n")
        chunk = @socket.readpartial(4096)
        head << chunk
      end
      head, rest = head.split("\r\n\r\n", 2)
      @status = head.lines.first.strip
      @head_lines = head.lines.drop(1).map(&:strip)
      @fields = @head_lines.to_h { |line| line.split(": ", 2).then { |name, value| [name.downcase, value] } }
      if @status.start_with?("HTTP/1.1 101")
        @decoder.feed(rest.to_s)
      else
        @body = rest.to_s + @socket.read.to_s
      end
      self
    rescue EOFError
      @status = "closed"
      self
    end

    def compression=(value)
      @decoder.compression = value
    end

    def send_frame(opcode, payload, fin: true)
      @socket.write(WS.append_masked("".b, opcode, payload, fin, MASK))
    end

    def write(bytes)
      @socket.write(bytes)
    end

    # [event, payload], [:close, code, reason], or nil at the end.
    def next_event(timeout = 5)
      loop do
        event = @decoder.next_event
        return [:close, @decoder.close_code, @decoder.payload] if event == Decoder::CLOSE_FRAME
        return [event, @decoder.payload] if event != Decoder::NONE
        raise "no frame within #{timeout} seconds" unless @socket.wait_readable(timeout)

        begin
          @decoder.feed(@socket.readpartial(65_536))
        rescue EOFError, Errno::ECONNRESET
          return nil
        end
      end
    end

    def decoder
      @decoder
    end

    def eof?
      @socket.wait_readable(5) && @socket.read(1).nil?
    rescue Errno::ECONNRESET
      true
    end

    def close
      @socket.close
    end
  end

  # upgrade: false leaves the WebSocket upgrade off.
  def start(app = App.new, upgrade: true)
    start_server(app, websocket: upgrade) do |config|
      config.preface_timeout = 0.5
      yield config if block_given?
    end
    @ws_path = @path
    @peers = []
  end

  def teardown
    @peers&.each do |peer|
      peer.close
    rescue IOError
      nil
    end
    super
  end

  def peer
    one = Peer.new(@ws_path)
    @peers << one
    one
  end

  def test_handshake_echo_and_close
    log = Log.new
    start { |config| config.access_log = log }
    one = peer.upgrade("/cable", ["Sec-WebSocket-Protocol: chat, superchat", "Origin: http://example.test"])

    assert_equal "HTTP/1.1 101 Switching Protocols", one.status
    assert_equal ["websocket", "Upgrade", SAMPLE_ACCEPT, "chat"], one.fields.values_at("upgrade", "connection", "sec-websocket-accept", "sec-websocket-protocol")
    assert_match(/GMT\z/, one.fields["date"])
    assert_equal "tana-tunnel", @app.seen.pop
    one.send_frame(WS::TEXT, "café")

    assert_equal [Decoder::TEXT_MESSAGE, "echo café"], one.next_event
    one.send_frame(WS::BINARY, "\x00\xff".b)

    assert_equal [Decoder::BINARY_MESSAGE, "\x00\xff".b], one.next_event
    one.send_frame(WS::PING, "p")

    assert_equal [Decoder::PONG_FRAME, "p"], one.next_event
    one.send_frame(WS::CLOSE, "\x03\xe8bye".b)

    assert_equal [:close, 1000, ""], one.next_event
    assert_equal "1000 ", @app.seen.pop
    assert_predicate one, :eof?
    assert_equal 1, @server.counters.requests_total
    assert_includes log.read, "GET /cable status=101 bytes=0 "
  end

  # 300 KB each way, in fragments from the client.
  def test_large_messages
    start
    one = peer.upgrade
    message = "m" * 300_000
    one.send_frame(WS::TEXT, message.byteslice(0, 100_000), fin: false)
    one.send_frame(WS::CONTINUATION, message.byteslice(100_000, 200_000))

    assert_equal [Decoder::TEXT_MESSAGE, "echo #{message}"], one.next_event
  end

  # A frame in the same write as the request head.
  def test_frame_bytes_behind_the_request_head
    start
    one = peer
    frame = WS.append_masked("".b, WS::TEXT, "early", true, MASK)
    one.request(["GET /cable HTTP/1.1", "Host: h", "Upgrade: websocket", "Connection: Upgrade", "Sec-WebSocket-Key: #{SAMPLE_KEY}", "Sec-WebSocket-Version: 13"], frame)

    assert_equal [Decoder::TEXT_MESSAGE, "echo early"], one.next_event
  end

  def test_rack_protocol_upgrade_does_not_duplicate_sec_websocket_accept
    app = lambda do |_env|
      headers = { "rack.protocol" => "websocket", "sec-websocket-accept" => SAMPLE_ACCEPT }
      [200, headers, ->(stream) { stream.close }]
    end
    start(Tana::Rack::Adapter.new(app))
    one = peer.upgrade("/cable")

    assert_equal "HTTP/1.1 101 Switching Protocols", one.status
    accept_lines = one.head_lines.select { |line| line.downcase.start_with?("sec-websocket-accept:") }
    assert_equal ["sec-websocket-accept: #{SAMPLE_ACCEPT}"], accept_lines.map { |l| l.sub(/\A[^:]+/, &:downcase) }
  end

  def test_rack_upgrade_sets_server_port_from_tcp_listener_when_host_omits_port
    seen = Queue.new
    app = lambda do |env|
      seen << [env["SERVER_NAME"], env["SERVER_PORT"], env["HTTP_HOST"]]
      [200, { "rack.protocol" => "websocket" }, ->(stream) { stream.close }]
    end
    server = Tana::Server.new(Tana::Rack::Adapter.new(app), Tana::Server::Config.new)
    Tana::Server::Upgrade.enable(server)
    port = server.listen_tcp("127.0.0.1", 0)
    server.start

    TCPSocket.open("127.0.0.1", port) do |sock|
      sock.write(
        "GET /cable HTTP/1.1\r\nHost: example.test\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n" \
        "Sec-WebSocket-Key: #{SAMPLE_KEY}\r\nSec-WebSocket-Version: 13\r\n\r\n",
      )
      assert_includes sock.read, "HTTP/1.1 101 Switching Protocols\r\n"
    end
    assert_equal ["example.test", port.to_s, "example.test"], seen.pop
  ensure
    server&.stop(1.0)
  end

  def test_permessage_deflate
    start
    one = peer.upgrade("/cable?deflate", ["Sec-WebSocket-Extensions: permessage-deflate; client_max_window_bits"])

    assert_equal "permessage-deflate; server_no_context_takeover; client_no_context_takeover", one.fields["sec-websocket-extensions"]
    one.compression = true
    one.send_frame(WS::TEXT, "long " * 100)
    event, payload = one.next_event

    assert_equal Decoder::TEXT_MESSAGE, event
    assert one.decoder.compressed
    assert_equal "echo #{"long " * 100}", Tana::WebSocket::Deflate.negotiate("permessage-deflate").inflate(payload, 10_000)
  end

  # A request that is no WebSocket upgrade gets a 426 that says the
  # server speaks HTTP/2, and the error hook hears of it once.
  def test_plain_http1_requests_get_a_426
    start
    {
      ["GET / HTTP/1.1", "Host: h"] => "HTTP1-UPGRADE",
      ["GET / HTTP/1.0", "Connection: close"] => "HTTP1-VERSION",
      ["POST /cable HTTP/1.1", "Host: h", "Content-Length: 0"] => "HTTP1-METHOD",
      ["GET /cable HTTP/1.1", "Host: h", "Upgrade: websocket", "Connection: Upgrade", "Sec-WebSocket-Key: #{SAMPLE_KEY}", "Content-Length: 5"] => "HTTP1-BODY",
    }.each do |lines, rule|
      one = peer.request(lines)

      assert_equal ["HTTP/1.1 426 Upgrade Required", "HTTP/2.0", "Upgrade, close"], [one.status, *one.fields.values_at("upgrade", "connection")], lines.first
      assert_includes one.body, "This server (Tana) speaks HTTP/2, and the request came as HTTP/1.x.", lines.first
      assert_includes one.body, "Set the proxy in front of the server to speak HTTP/2 to it.", lines.first
      assert_includes one.body, "refused by the rule #{rule}.", lines.first
      assert_equal one.body.bytesize.to_s, one.fields["content-length"]
    end
    assert_equal 4, @server.counters.event("refused.http1")
    assert_equal 0, @server.counters.requests_total
    assert_equal "listener: a client sent an HTTP/1.x request and got a 426: the proxy in front has to speak HTTP/2 to Tana", @errors.pop
    assert_predicate @errors, :empty?
    wait_until { @server.counters.connections_active == 0 }
  end

  def test_malformed_requests_get_a_400
    start
    {
      ["GET /cable HTTP/1.1", "Host: h", "Upgrade: websocket", "Connection: Upgrade", "Sec-WebSocket-Key: #{SAMPLE_KEY}", "x_under: 1"] => "REQUEST-FIELD-UNDERSCORE",
      ["GET /cable HTTP/1.1", "Host : h"] => "HTTP1-FIELD-NAME",
      ["GET /cable HTTP/1.1", "Upgrade: websocket", "Connection: Upgrade", "Sec-WebSocket-Key: #{SAMPLE_KEY}"] => "HTTP1-HOST",
      ["GET /cable HTTP/1.1", "Host: h", "Upgrade: websocket", "Connection: Upgrade", "Sec-WebSocket-Key: short"] => "HTTP1-WEBSOCKET-KEY",
    }.each do |lines, rule|
      one = peer.request(lines)

      assert_equal ["HTTP/1.1 400 Bad Request", rule, "close"], [one.status, one.body, one.fields["connection"]], lines.first
    end
    assert_equal 4, @server.counters.event("rejected.input")
  end

  def test_head_over_upgrade_only_listener
    start
    one = peer.request(["HEAD / HTTP/1.1", "Host: h"])
    assert_equal "HTTP/1.1 426 Upgrade Required", one.status
    assert_empty one.body
  end

  def test_head_over_http2_only_listener
    start(upgrade: false)
    one = peer.request(["HEAD / HTTP/1.1", "Host: h"])
    assert_equal "HTTP/1.1 426 Upgrade Required", one.status
    assert_empty one.body
  end

  # With no upgrade enabled, a WebSocket upgrade gets the 426 too.
  def test_server_with_no_websocket_upgrade
    start(upgrade: false)
    one = peer.upgrade

    assert_equal "HTTP/1.1 426 Upgrade Required", one.status
    assert_equal "This server (Tana) speaks HTTP/2, and the request came as HTTP/1.x.\nSet the proxy in front of the server to speak HTTP/2 to it.\n", one.body
    refute_includes one.body, "A WebSocket upgrade"
    assert_equal "hello", client.request("GET", "/").body
    wait_until { @server.counters.connections_active == 1 }
  end

  class Log
    def initialize
      @lines = Queue.new
    end

    def log(line)
      @lines << line
    end

    def read
      @lines.pop(timeout: 1)
    end
  end

  # RFC 6455 4.2.2: the answer to another version is a 426 with the
  # version of the server.
  def test_websocket_version
    log = Log.new
    start { |config| config.access_log = log }
    one = peer.request(["GET /cable HTTP/1.1", "Host: h", "Upgrade: websocket", "Connection: Upgrade", "Sec-WebSocket-Key: #{SAMPLE_KEY}", "Sec-WebSocket-Version: 8"])

    assert_equal ["HTTP/1.1 426 Upgrade Required", "WEBSOCKET-VERSION", "13", "websocket"], [one.status, one.body, *one.fields.values_at("sec-websocket-version", "upgrade")]
    assert_includes log.read, "status=426 bytes=#{one.body.bytesize} "
  end

  # An app that answers the request with no WebSocket: the response
  # goes out as an HTTP/1.1 response and the connection closes.
  def test_app_that_does_not_accept
    start
    one = peer.upgrade("/")

    assert_equal ["HTTP/1.1 200 OK", "hello", "5", "close", "text/plain"], [one.status, one.body, *one.fields.values_at("content-length", "connection", "content-type")]
    one = peer.upgrade("/raise")

    assert_equal ["HTTP/1.1 500 Internal Server Error", ""], [one.status, one.body]
    assert_equal "app: app failure", @errors.pop
    one = peer.upgrade("/stream")

    assert_equal "HTTP/1.1 200 OK", one.status
  end

  def test_head_that_does_not_arrive
    start
    one = peer
    one.write("GET /cable HTTP/1.1\r\nHost: h\r\n")

    assert_predicate one, :eof?
    assert_operator @server.counters.event("timeout.preface"), :>=, 1
    one = peer.request(["GET /cable HTTP/1.1", "x: #{"a" * 20_000}"])

    assert_equal ["HTTP/1.1 400 Bad Request", "HTTP1-HEAD-LENGTH"], [one.status, one.body]
  end

  def test_tunnel_limit
    start { |config| config.max_tunnels = 1 }
    first = peer.upgrade
    second = peer.upgrade

    assert_equal "HTTP/1.1 101 Switching Protocols", first.status
    assert_equal "HTTP/1.1 503 Service Unavailable", second.status
    assert_equal 1, @server.counters.event("refused.tunnel")
    first.send_frame(WS::CLOSE, "\x03\xe8".b)
    first.next_event
    wait_until { @app.seen.size >= 2 }

    assert_equal "HTTP/1.1 101 Switching Protocols", peer.upgrade.status
  end

  # The keepalive of the connection: a Ping, then the close with 1001.
  def test_keepalive_timeout
    start
    one = peer.upgrade("/cable?idle")

    assert_equal [Decoder::PING_FRAME, ""], one.next_event
    assert_equal [:close, 1001, "TIMEOUT-TUNNEL"], one.next_event
    @app.seen.pop

    assert_equal "1001 TIMEOUT-TUNNEL", @app.seen.pop
    assert_equal 1, @server.counters.event("timeout.tunnel")
  end

  # enqueue to a client that reads: 500 KB, more than the socket
  # takes at once, arrive in order.
  def test_enqueue_to_a_client_that_reads
    start
    one = peer.upgrade("/feed")
    50.times do |i|
      event, payload = one.next_event

      assert_equal Decoder::TEXT_MESSAGE, event
      assert payload.start_with?("#{i} x"), "message #{i}"
    end
    assert_equal 0, @server.counters.event("tunnel.slow").to_i
  end

  # A client that does not read: the socket fills, the bytes are held
  # up to the bound, and the connection is ended.
  def test_slow_consumer
    start { |config| config.tunnel_max_pending_bytes = 100_000 }
    peer.upgrade("/feed?count=200")

    assert_equal "1008 WEBSOCKET-SLOW-CONSUMER", @app.seen.pop(timeout: 5)
    assert_equal 1, @server.counters.event("tunnel.slow")
  end

  # The client address from a trusted proxy on the UNIX socket.
  def test_forwarded_address
    app = Class.new do
      def call(request, response)
        socket = response.accept_websocket(request)
        socket.write("address=#{request.remote_address} scheme=#{request.hop_scheme} method=#{request.request_method} protocol=#{request.protocol} authority=#{request.authority}")
        socket.close
      end
    end.new
    start(app) { |config| config.proxy = Tana::Server::Proxy.new(Tana::Server::Proxy::X_FORWARDED_FOR, [], unix: true) }
    one = peer.upgrade("/x", ["X-Forwarded-For: 203.0.113.9"])

    assert_equal [Decoder::TEXT_MESSAGE, "address=203.0.113.9 scheme=http method=CONNECT protocol=websocket authority=example.test"], one.next_event
    assert_equal [:close, 1000, ""], one.next_event
  end

  # HTTP/2 and a WebSocket over HTTP/1.1 on one listener.
  def test_http2_and_a_websocket_on_one_listener
    start

    assert_equal "hello", client.request("GET", "/").body
    one = peer.upgrade
    one.send_frame(WS::TEXT, "x")

    assert_equal [Decoder::TEXT_MESSAGE, "echo x"], one.next_event
  end

  # The stop of the server sends a Close frame with 1001.
  def test_stop_closes_open_websockets
    start
    one = peer.upgrade
    @app.seen.pop
    stopper = Thread.new { @server.stop(1.0) }

    assert_equal [:close, 1001, ""], one.next_event
    one.send_frame(WS::CLOSE, "\x03\xe9".b)
    stopper.join

    assert_equal "1001 ", @app.seen.pop
    @server = nil
  end

  def test_accept_value
    assert_equal SAMPLE_ACCEPT, Tana::Server::Upgrade.accept_value(SAMPLE_KEY)
  end

  class StallWriterApp
    def initialize(done)
      @done = done
    end

    def call(request, response)
      socket = response.accept_websocket(request)
      socket.write("w" * 2_000_000)
    ensure
      @done << true
    end
  end

  def test_write_timeout_ends_stalled_websocket
    done = Thread::Queue.new
    start(StallWriterApp.new(done)) do |config|
      config.send_buffer_size = 8_192
      config.write_timeout = 0.15
    end
    peer.upgrade("/stall")

    assert done.pop(timeout: 2.0)
    assert_operator @server.counters.event("timeout.write"), :>=, 1
    assert_empty @errors
  end

  def test_upgrade_only_mode_waits_for_head_before_taking_tunnel_slot
    start do |config|
      config.protocol = :h1_websocket
      config.max_tunnels = 1
      config.preface_timeout = 2.0
    end
    stall = peer
    stall.write("GET /cable HTTP/1.1\r\n")
    sleep(0.1)

    good = peer
    good.upgrade("/cable")
    assert_equal "HTTP/1.1 101 Switching Protocols", good.status
  end

  def test_rescues_files_sink_close_without_leaking_requests_active
    bad_sink = Object.new
    def bad_sink.close = raise("sink close boom")

    app = lambda do |req, res|
      req.instance_variable_set(:@files, bad_sink)
      ws = res.accept_websocket(req)
      ws.close
    end
    start(app) { |config| config.protocol = :h1_websocket }
    one = peer.upgrade("/cable")
    assert_equal "HTTP/1.1 101 Switching Protocols", one.status
    one.close
    wait_until { @server.counters.requests_active == 0 }
    assert_equal 0, @server.counters.requests_active
  end
end
