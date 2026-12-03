require "support/server_helper"
require "tana/rack"
require "tana/server/http1"
require "tana/websocket"
require "tana/websocket/decoder"

class TestServerHTTP1 < Minitest::Test
  include ServerTest

  def test_append_fields_preserves_custom_empty_and_repeated_values
    fields = Tana::Response.new(nil, false).fields
    fields.add("set-cookie", "a=1")
    fields.add("x-custom", "")
    fields.add("set-cookie", "b=2")
    fields.add("etag", "")
    out = +"head\r\n"
    Tana::Server::HTTP1::Transport.append_fields(out, fields)
    assert_equal "head\r\nset-cookie: a=1\r\nx-custom: \r\nset-cookie: b=2\r\netag: \r\n", out
  end

  SAMPLE_KEY = "dGhlIHNhbXBsZSBub25jZQ==".freeze
  SAMPLE_ACCEPT = "s3pPLMBiTxaQ9kYGzzhZRbK+xOo=".freeze
  WS = Tana::WebSocket
  Decoder = Tana::WebSocket::Decoder

  class HTTP1App
    attr_reader :seen

    def initialize
      @seen = Thread::Queue.new
      @gate = Thread::Queue.new
    end

    def release
      @gate << true
    end

    def call(request, response)
      case request.path
      when "/"
        response["content-type"] = "text/plain"
        response.deliver("hello #{request.http_version}")
      when "/echo"
        body = request.body.read_all
        trailers = request.trailers
        response["x-method"] = request.request_method
        response["x-length"] = request.body.length.to_s
        response["x-trailer"] = trailers["x-check"] if trailers && trailers["x-check"]
        response["content-type"] = "application/octet-stream"
        response.deliver(body)
      when "/stream"
        response["content-type"] = "text/plain"
        response.write("part1-")
        response.write("part2")
        response.trailers.add("x-done", "yes")
        response.finish
      when "/early"
        hints = Tana::Fields.new(Tana::HTTP2::HPACK::Block.new)
        hints.add("link", "</app.css>; rel=preload; as=style")
        response.informational(103, hints)
        response["content-type"] = "text/plain"
        response.deliver("ok")
      when "/no-content"
        response.status = 204
        response.finish
      when "/head"
        response["content-type"] = "text/plain"
        response.deliver("body-bytes")
      when "/hold"
        @seen << request.path
        @gate.pop
        response.deliver("released")
      when "/stall"
        response["content-type"] = "application/octet-stream"
        response.deliver("s" * 2_000_000)
      when "/ws"
        socket = response.accept_websocket(request)
        while (msg = socket.read)
          socket.write("ws:#{msg}")
        end
      when "/address"
        response.deliver("#{request.remote_address}|#{request.hop_scheme}|#{request.authority}")
      when "/raise"
        raise "boom"
      else
        response.status = 404
        response.deliver("not found")
      end
    end
  end

  class RawPeer
    def initialize(path, socket: nil)
      @socket = socket || UNIXSocket.new(path)
      @socket.timeout = 5
      @buffer = String.new(encoding: Encoding::BINARY)
    end

    def write(bytes)
      @socket.write(bytes)
    end

    def read_response(head_only: false)
      head = read_head
      lines = head.split("\r\n")
      status = lines.shift
      fields = {}
      lines.each do |line|
        name, value = line.split(": ", 2)
        fields[name.downcase] = value
      end
      code = status.split(" ")[1].to_i
      if head_only || code == 204 || code == 304 || (code >= 100 && code < 200)
        return [status, fields, "", nil]
      end

      if fields["transfer-encoding"] == "chunked"
        decoder = Tana::HTTP1::Chunked.new
        body = String.new(encoding: Encoding::BINARY)
        until decoder.done?
          if @buffer.empty?
            chunk = @socket.readpartial(16_384)
            @buffer.append_as_bytes(chunk)
          end
          consumed = decoder.feed(@buffer)
          @buffer.bytesplice(0, consumed, "") if consumed > 0
          data = decoder.take_data
          body.append_as_bytes(data) unless data.empty?
        end
        [status, fields, body, decoder.trailers]
      elsif fields.key?("content-length")
        want = fields["content-length"].to_i
        while @buffer.bytesize < want
          @buffer.append_as_bytes(@socket.readpartial(16_384))
        end
        body = @buffer.byteslice(0, want)
        @buffer.bytesplice(0, want, "")
        [status, fields, body, nil]
      else
        rest = @buffer.dup
        @buffer.clear
        begin
          while (chunk = @socket.readpartial(16_384))
            rest.append_as_bytes(chunk)
          end
        rescue EOFError
          nil
        end
        [status, fields, rest, nil]
      end
    end

    def read_head
      while true
        idx = @buffer.byteindex("\r\n\r\n")
        if idx
          head = @buffer.byteslice(0, idx)
          @buffer.bytesplice(0, idx + 4, "")
          return head
        end
        @buffer.append_as_bytes(@socket.readpartial(16_384))
      end
    end

    def read_raw(n)
      while @buffer.bytesize < n
        @buffer.append_as_bytes(@socket.readpartial(16_384))
      end
      out = @buffer.byteslice(0, n)
      @buffer.bytesplice(0, n, "")
      out
    end

    def eof?
      return false unless @buffer.empty?

      @socket.read(1).nil?
    rescue IOError, SystemCallError
      true
    end

    def socket
      @socket
    end

    def leftover
      @buffer
    end

    def close
      @socket.close
    rescue IOError, SystemCallError
      nil
    end
  end

  def start_http1(app = HTTP1App.new, &block)
    @http1_app = app
    start_server(app) do |config|
      config.health_path = "/up"
      block&.call(config)
    end
    @server.stop(1.0)
    @server = Tana::Server.new(app, @server.config)
    Tana::Server::HTTP1.enable(@server)
    @server.listen_unix(@path)
    @server.start
  end

  def peer
    p = RawPeer.new(@path)
    @peers ||= []
    @peers << p
    p
  end

  def teardown
    @peers&.each(&:close)
    super
  end

  def test_fresh_http1_connections_reuse_pool_threads
    threads = Queue.new
    app = lambda do |_request, response|
      threads << Thread.current
      response.deliver("ok")
    end
    start_http1(app) { |config| config.protocol = :h1 }
    5.times do
      client = peer
      client.write("GET / HTTP/1.1\r\nHost: example.test\r\nConnection: close\r\n\r\n")
      assert_equal "ok", client.read_response[2]
      assert_predicate client, :eof?
    end
    workers = Array.new(5) { threads.pop(timeout: 1) }
    refute_includes workers, nil
    assert_operator workers.uniq.size, :<, 5
  end

  def test_cluster_reader_serves_a_burst_with_one_app_slot
    start_http1 do |config|
      config.worker_id = 0
      config.max_threads = 1
      config.max_queue = 16
    end
    clients = Array.new(12) { peer }
    clients.each { |io| io.write("GET / HTTP/1.1\r\nHost: example.test\r\nConnection: close\r\n\r\n") }
    clients.each do |io|
      assert_equal "hello HTTP/1.1", io.read_response[2]
      assert_predicate io, :eof?
    end
    assert_empty @errors
  end

  def test_stop_waits_for_a_request_on_the_reader
    start_http1 { |config| config.protocol = :h1 }
    client = peer
    client.write("GET /hold HTTP/1.1\r\nHost: example.test\r\n\r\n")
    assert_equal "/hold", @http1_app.seen.pop(timeout: 2)
    assert_equal 0, @server.connection_count
    stopper = Thread.new { @server.stop }
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 2
    sleep 0.001 until @server.stopping? || Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline
    assert @server.stopping?
    @http1_app.release
    assert_equal "released", client.read_response[2]
    assert_predicate client, :eof?
    assert stopper.join(2)
  ensure
    @http1_app.release
    stopper&.join(2)
  end

  def test_first_request_line_crosses_the_protocol_read
    start_http1 { |config| config.protocol = :h1 }
    client = peer
    client.write("GET /?q=#{"a" * 5000} HTTP/1.1\r\nHost: example.test\r\nConnection: close\r\n\r\n")
    assert_equal "hello HTTP/1.1", client.read_response[2]
    assert_predicate client, :eof?
  end

  def test_large_closing_response_keeps_the_head_buffer_small
    sizes = Queue.new
    body = "a" * 10_240
    app = lambda do |_request, response|
      response.deliver(body)
      transport = response.instance_variable_get(:@transport)
      sizes << transport.instance_variable_get(:@out).bytesize
    end
    start_http1(app)
    client = peer
    client.write("GET / HTTP/1.1\r\nHost: example.test\r\nConnection: close\r\n\r\n")
    assert_equal body, client.read_response[2]
    assert_predicate client, :eof?
    assert_operator sizes.pop(timeout: 1), :<, 1024
  end

  def test_keep_alive_multiple_requests_and_http2_on_same_listener
    start_http1
    p = peer

    p.write("GET / HTTP/1.1\r\nHost: example.test\r\n\r\n")
    status1, fields1, body1, = p.read_response
    assert_equal "HTTP/1.1 200 OK", status1
    assert_equal "hello HTTP/1.1", body1
    assert_equal "14", fields1["content-length"]
    assert_nil fields1["connection"]

    # Second request on the same persistent connection.
    p.write("POST /echo HTTP/1.1\r\nHost: example.test\r\nContent-Length: 5\r\n\r\nworld")
    status2, fields2, body2, = p.read_response
    assert_equal "HTTP/1.1 200 OK", status2
    assert_equal "world", body2
    assert_equal "POST", fields2["x-method"]
    assert_equal "5", fields2["x-length"]

    # Third request asks to close.
    p.write("GET / HTTP/1.1\r\nHost: example.test\r\nConnection: close\r\n\r\n")
    status3, fields3, body3, = p.read_response
    assert_equal "HTTP/1.1 200 OK", status3
    assert_equal "hello HTTP/1.1", body3
    assert_equal "close", fields3["connection"]
    assert_predicate p, :eof?

    # HTTP/2 works on the same listener.
    h2 = client
    res = h2.request("GET", "/")
    assert_equal [200, "hello HTTP/2"], [res.status, res.body]
  end

  def test_chunked_request_body_and_trailers_and_chunked_response
    start_http1
    p = peer

    p.write(
      "POST /echo HTTP/1.1\r\nHost: example.test\r\nTransfer-Encoding: chunked\r\n\r\n" \
      "5\r\nhello\r\n6\r\n chunk\r\n0\r\nX-Check: 42\r\n\r\n",
    )
    status, fields, body, = p.read_response
    assert_equal "HTTP/1.1 200 OK", status
    assert_equal "hello chunk", body
    assert_equal "42", fields["x-trailer"]
    assert_equal "11", fields["x-length"]

    # Chunked streaming response with trailers on the same keep-alive socket.
    p.write("GET /stream HTTP/1.1\r\nHost: example.test\r\n\r\n")
    status2, fields2, body2, trailers2 = p.read_response
    assert_equal "HTTP/1.1 200 OK", status2
    assert_equal "chunked", fields2["transfer-encoding"]
    assert_equal "part1-part2", body2
    refute_nil trailers2
    assert_equal "yes", trailers2["x-done"]

    # Connection stays reusable after chunked response + trailers.
    p.write("GET / HTTP/1.1\r\nHost: example.test\r\n\r\n")
    status3, _, body3, = p.read_response
    assert_equal ["HTTP/1.1 200 OK", "hello HTTP/1.1"], [status3, body3]
  end

  def test_large_streaming_upload_above_body_buffer_limit
    start_http1 { |config| config.body_buffer_limit = 64 }
    p = peer
    payload = "a" * 100_000
    writer = Thread.new do
      p.write("POST /echo HTTP/1.1\r\nHost: example.test\r\nContent-Length: #{payload.bytesize}\r\n\r\n")
      offset = 0
      while offset < payload.bytesize
        p.write(payload.byteslice(offset, 8_192))
        offset += 8_192
      end
    end

    status, fields, body, = p.read_response
    writer.join(5.0)
    assert_equal "HTTP/1.1 200 OK", status
    assert_equal payload.bytesize, body.bytesize
    assert_equal payload, body
    assert_equal payload.bytesize.to_s, fields["x-length"]
  end

  def test_http10_close_and_keep_alive_and_no_103
    start_http1
    p1 = peer
    p1.write("GET /early HTTP/1.0\r\nHost: example.test\r\n\r\n")
    # HTTP/1.0 must not receive 103 Early Hints.
    status, fields, body, = p1.read_response
    assert_equal "HTTP/1.1 200 OK", status
    assert_equal "ok", body
    assert_equal "close", fields["connection"]
    assert_predicate p1, :eof?

    # HTTP/1.0 with Connection: keep-alive stays open.
    p2 = peer
    p2.write("GET / HTTP/1.0\r\nHost: example.test\r\nConnection: keep-alive\r\n\r\n")
    s1, f1, b1, = p2.read_response
    assert_equal ["HTTP/1.1 200 OK", "keep-alive", "hello HTTP/1.0"], [s1, f1["connection"], b1]
    p2.write("GET / HTTP/1.0\r\nHost: example.test\r\n\r\n")
    s2, f2, b2, = p2.read_response
    assert_equal ["HTTP/1.1 200 OK", "close", "hello HTTP/1.0"], [s2, f2["connection"], b2]
    assert_predicate p2, :eof?
  end

  def test_expect_100_continue_early_hints_head_and_204
    start_http1
    p = peer

    # Expect: 100-continue
    p.write("POST /echo HTTP/1.1\r\nHost: example.test\r\nContent-Length: 5\r\nExpect: 100-continue\r\n\r\n")
    s100, = p.read_response
    assert_equal "HTTP/1.1 100 Continue", s100
    p.write("hello")
    s200, _, body, = p.read_response
    assert_equal ["HTTP/1.1 200 OK", "hello"], [s200, body]

    # 103 Early Hints followed by 200
    p.write("GET /early HTTP/1.1\r\nHost: example.test\r\n\r\n")
    s103, f103, = p.read_response
    assert_equal "HTTP/1.1 103 Early Hints", s103
    assert_equal "</app.css>; rel=preload; as=style", f103["link"]
    s_final, _, b_final, = p.read_response
    assert_equal ["HTTP/1.1 200 OK", "ok"], [s_final, b_final]

    # HEAD response carries content-length and no body
    p.write("HEAD /head HTTP/1.1\r\nHost: example.test\r\n\r\n")
    s_head, f_head, b_head, = p.read_response(head_only: true)
    assert_equal ["HTTP/1.1 200 OK", "10", ""], [s_head, f_head["content-length"], b_head]

    # 204 No Content has no content-length and no body
    p.write("GET /no-content HTTP/1.1\r\nHost: example.test\r\n\r\n")
    s_204, f_204, b_204, = p.read_response
    assert_equal "HTTP/1.1 204 No Content", s_204
    assert_nil f_204["content-length"]
    assert_equal "", b_204
  end

  def test_health_path_and_limits
    start_http1 { |config| config.max_body_size = 16 }

    p_health = peer
    p_health.write("GET /up HTTP/1.1\r\nHost: example.test\r\n\r\n")
    sh, _, bh, = p_health.read_response
    assert_equal ["HTTP/1.1 200 OK", "ok\n"], [sh, bh]

    # Pipelined requests in one write arrive in order.
    p_pipe = peer
    p_pipe.write("GET / HTTP/1.1\r\nHost: example.test\r\n\r\nPOST /echo HTTP/1.1\r\nHost: example.test\r\nContent-Length: 4\r\n\r\npingGET /up HTTP/1.1\r\nHost: example.test\r\nConnection: close\r\n\r\n")
    sp1, _, bp1, = p_pipe.read_response
    sp2, _, bp2, = p_pipe.read_response
    sp3, _, bp3, = p_pipe.read_response
    assert_equal ["HTTP/1.1 200 OK", "hello HTTP/1.1"], [sp1, bp1]
    assert_equal ["HTTP/1.1 200 OK", "ping"], [sp2, bp2]
    assert_equal ["HTTP/1.1 200 OK", "ok\n"], [sp3, bp3]
    assert_predicate p_pipe, :eof?

    # Body over max_body_size -> 413.
    p_big = peer
    p_big.write("POST /echo HTTP/1.1\r\nHost: example.test\r\nContent-Length: 32\r\n\r\n")
    s413, _, b413, = p_big.read_response
    assert_equal ["HTTP/1.1 413 Payload Too Large", "LIMIT-BODY"], [s413, b413]

    # CL+TE smuggling -> 400.
    p_bad = peer
    p_bad.write("POST /echo HTTP/1.1\r\nHost: example.test\r\nContent-Length: 5\r\nTransfer-Encoding: chunked\r\n\r\n")
    s400, _, b400, = p_bad.read_response
    assert_equal ["HTTP/1.1 400 Bad Request", "HTTP1-CL-TE"], [s400, b400]

    # Unknown Expect -> 417.
    p_exp = peer
    p_exp.write("POST /echo HTTP/1.1\r\nHost: example.test\r\nExpect: bogus\r\n\r\n")
    s417, _, b417, = p_exp.read_response
    assert_equal ["HTTP/1.1 417 Expectation Failed", "HTTP1-EXPECT"], [s417, b417]
  end

  # A refused request with a body the server does not read: the server
  # reads and drops the body before it closes, so the client finishes
  # its write and reads the 503.
  def test_refused_request_body_is_drained_before_close
    start_http1 do |config|
      config.max_threads = 1
      config.max_queue = 0
    end
    p_hold = peer
    p_hold.write("GET /hold HTTP/1.1\r\nHost: example.test\r\n\r\n")
    assert_equal "/hold", @http1_app.seen.pop(timeout: 2)

    body = "b" * 4_194_304
    p_full = peer
    p_full.write("POST /echo HTTP/1.1\r\nHost: example.test\r\ncontent-length: #{body.bytesize}\r\n\r\n")
    p_full.write(body)
    status, fields, = p_full.read_response

    assert_equal ["HTTP/1.1 503 Service Unavailable", "close"], [status, fields["connection"]]
    @http1_app.release
    assert_equal "HTTP/1.1 200 OK", p_hold.read_response[0]
  end

  def test_pool_exhaustion_returns_503
    start_http1 do |config|
      config.max_threads = 1
      config.max_queue = 0
    end

    # Health check answered while pool slot is held.
    p_hold = peer
    p_hold.write("GET /hold HTTP/1.1\r\nHost: example.test\r\n\r\n")
    assert_equal "/hold", @http1_app.seen.pop(timeout: 2)

    p_health = peer
    p_health.write("GET /up HTTP/1.1\r\nHost: example.test\r\n\r\n")
    sh, _, bh, = p_health.read_response
    assert_equal ["HTTP/1.1 200 OK", "ok\n"], [sh, bh]

    # Pool full -> 503.
    p_full = peer
    p_full.write("GET / HTTP/1.1\r\nHost: example.test\r\n\r\n")
    sf, ff, = p_full.read_response
    assert_equal ["HTTP/1.1 503 Service Unavailable", "close"], [sf, ff["connection"]]
    assert_equal 1, @server.counters.event("refused.pool")

    @http1_app.release
    sr, _, br, = p_hold.read_response
    assert_equal ["HTTP/1.1 200 OK", "released"], [sr, br]
  end

  def test_websocket_upgrade_through_http1_handler
    start_http1
    p = peer
    p.write(
      "GET /ws HTTP/1.1\r\nHost: example.test\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n" \
      "Sec-WebSocket-Key: #{SAMPLE_KEY}\r\nSec-WebSocket-Version: 13\r\n\r\n",
    )
    status, fields, = p.read_response(head_only: true)
    assert_equal "HTTP/1.1 101 Switching Protocols", status
    assert_equal SAMPLE_ACCEPT, fields["sec-websocket-accept"]

    mask = "\x37\xfa\x21\x3d".b
    p.write(WS.append_masked(String.new(encoding: Encoding::BINARY), WS::TEXT, "ping", true, mask))
    decoder = Decoder.new(65_536, false)
    decoder.feed(p.leftover) unless p.leftover.empty?
    event = decoder.next_event
    while event == Decoder::NONE
      decoder.feed(p.socket.readpartial(4096))
      event = decoder.next_event
    end
    assert_equal [Decoder::TEXT_MESSAGE, "ws:ping"], [event, decoder.payload]

    p.write(WS.append_masked(String.new(encoding: Encoding::BINARY), WS::CLOSE, "\x03\xe8".b, true, mask))
    event = decoder.next_event
    while event == Decoder::NONE
      decoder.feed(p.socket.readpartial(4096))
      event = decoder.next_event
    end
    assert_equal Decoder::CLOSE_FRAME, event
  end

  def test_rack_protocol_explicitly_accepts_upgrade
    app = ->(_) { [101, { "rack.protocol" => "websocket" }, ->(stream) { stream.close }] }
    start_http1(Tana::Rack::Adapter.new(app))
    p = peer
    p.write(
      "GET /ws HTTP/1.1\r\nHost: example.test\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n" \
      "Sec-WebSocket-Key: #{SAMPLE_KEY}\r\nSec-WebSocket-Version: 13\r\n\r\n",
    )
    status, fields, = p.read_response(head_only: true)
    assert_equal "HTTP/1.1 101 Switching Protocols", status
    assert_equal SAMPLE_ACCEPT, fields["sec-websocket-accept"]
  end

  def test_rack_protocol_upgrade_does_not_duplicate_sec_websocket_accept
    app = lambda do |_env|
      headers = { "rack.protocol" => "websocket", "sec-websocket-accept" => SAMPLE_ACCEPT }
      [200, headers, ->(stream) { stream.close }]
    end
    start_http1(Tana::Rack::Adapter.new(app))
    p = peer
    p.write(
      "GET /ws HTTP/1.1\r\nHost: example.test\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n" \
      "Sec-WebSocket-Key: #{SAMPLE_KEY}\r\nSec-WebSocket-Version: 13\r\n\r\n",
    )
    lines = p.send(:read_head).split("\r\n")
    assert_equal "HTTP/1.1 101 Switching Protocols", lines.first
    accept_lines = lines.select { |line| line.downcase.start_with?("sec-websocket-accept:") }
    assert_equal ["sec-websocket-accept: #{SAMPLE_ACCEPT}"], accept_lines.map { |l| l.sub(/\A[^:]+/, &:downcase) }
  end

  def test_rack_body_close_error_runs_response_finished_without_breaking_pipeline
    finished = Queue.new
    errors = StringIO.new
    app = lambda do |env|
      if env["PATH_INFO"] == "/first"
        body = Object.new
        body.define_singleton_method(:each) { |&block| block.call("first") }
        body.define_singleton_method(:close) { raise "close failure" }
        env["rack.response_finished"] << ->(_e, status, _h, err) { finished << [status, err&.message] }
        [200, { "content-type" => "text/plain" }, body]
      else
        [200, { "content-type" => "text/plain" }, ["second"]]
      end
    end
    start_http1(Tana::Rack::Adapter.new(app, errors: errors))

    p = peer
    p.write("GET /first HTTP/1.1\r\nHost: example.test\r\n\r\nGET /second HTTP/1.1\r\nHost: example.test\r\n\r\n")
    s1, _, b1, = p.read_response
    s2, _, b2, = p.read_response
    assert_equal ["HTTP/1.1 200 OK", "first"], [s1, b1]
    assert_equal ["HTTP/1.1 200 OK", "second"], [s2, b2]
    assert_equal [200, "close failure"], finished.pop
  end

  def test_rack_adapter_reports_http11_server_protocol
    rack_app = lambda do |env|
      [200, { "content-type" => "text/plain" }, ["#{env["SERVER_PROTOCOL"]} #{env["PATH_INFO"]} #{env["REQUEST_METHOD"]}"]]
    end
    start_http1(Tana::Rack::Adapter.new(rack_app))

    p = peer
    p.write("GET /hello HTTP/1.1\r\nHost: example.test\r\n\r\n")
    status, _, body, = p.read_response
    assert_equal ["HTTP/1.1 200 OK", "HTTP/1.1 /hello GET"], [status, body]

    h2 = client
    res = h2.request("GET", "/hello")
    assert_equal [200, "HTTP/2 /hello GET"], [res.status, res.body]
  end

  def test_rack_server_port_uses_tcp_listener_port_when_host_omits_port
    require "rack/lint"
    rack_app = Rack::Lint.new(lambda do |env|
      port = env.key?("SERVER_PORT") ? env["SERVER_PORT"] : "absent"
      host = env.key?("HTTP_HOST") ? env["HTTP_HOST"] : "absent"
      [200, { "content-type" => "text/plain" }, ["#{env["SERVER_NAME"]}|#{port}|#{host}"]]
    end)
    adapter = Tana::Rack::Adapter.new(rack_app, errors: StringIO.new)
    start_http1(adapter)

    unix_peer = peer
    unix_peer.write("GET / HTTP/1.1\r\nHost: example.test\r\n\r\nGET / HTTP/1.0\r\nHost: example.test\r\n\r\n")
    _, _, unix_h11, = unix_peer.read_response
    _, _, unix_h10, = unix_peer.read_response
    assert_equal "example.test|absent|example.test", unix_h11
    assert_equal "example.test|absent|example.test", unix_h10

    tcp_server = @server.class.new(adapter, Tana::Server::Config.new)
    Tana::Server::HTTP1.enable(tcp_server) if tcp_server.is_a?(Tana::Server)
    tcp_port = tcp_server.listen_tcp("127.0.0.1", 0)
    tcp_server.start
    begin
      TCPSocket.open("127.0.0.1", tcp_port) do |sock|
        tcp_peer = RawPeer.new(nil, socket: sock)
        tcp_peer.write(
          "GET / HTTP/1.1\r\nHost: example.test\r\n\r\n" \
          "GET / HTTP/1.1\r\nHost: [::1]\r\n\r\n" \
          "GET / HTTP/1.1\r\nHost: example.test:8080\r\n\r\n" \
          "GET / HTTP/1.0\r\nHost: example.test\r\n\r\n",
        )
        assert_equal "example.test|#{tcp_port}|example.test", tcp_peer.read_response[2]
        assert_equal "[::1]|#{tcp_port}|[::1]", tcp_peer.read_response[2]
        assert_equal "example.test|8080|example.test:8080", tcp_peer.read_response[2]
        assert_equal "example.test|#{tcp_port}|example.test", tcp_peer.read_response[2]
      end
    ensure
      tcp_server.stop(1.0)
    end
  end

  def test_write_timeout_and_idle_timeout
    start_http1 do |config|
      config.send_buffer_size = 8_192
      config.write_timeout = 0.15
      config.idle_timeout = 0.15
    end

    # Idle keep-alive connection closes after idle_timeout.
    p_idle = peer
    p_idle.write("GET / HTTP/1.1\r\nHost: example.test\r\n\r\n")
    s, = p_idle.read_response
    assert_equal "HTTP/1.1 200 OK", s
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 2.0
    sleep(0.01) until @server.counters.event("timeout.idle") >= 1 || Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
    assert_operator @server.counters.event("timeout.idle"), :>=, 1
    assert_predicate p_idle, :eof?

    # Stalled reader triggers write_timeout.
    p_stall = peer
    p_stall.write("GET /stall HTTP/1.1\r\nHost: example.test\r\n\r\n")
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 2.0
    sleep(0.01) until @server.counters.event("timeout.write") >= 1 || Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
    assert_operator @server.counters.event("timeout.write"), :>=, 1
  end

  # A socket that counts the reads that found no bytes.
  class CountingIO
    attr_reader :empty_reads

    def initialize(io)
      @io = io
      @empty_reads = 0
    end

    def read_nonblock(size, buffer, exception: false)
      result = @io.read_nonblock(size, buffer, exception: exception)
      @empty_reads += 1 if result == :wait_readable
      result
    end

    def respond_to_missing?(name, include_private = false) = @io.respond_to?(name, include_private)

    def method_missing(name, ...) = @io.public_send(name, ...)
  end

  def test_keep_alive_connection_waits_for_the_next_request_before_it_reads
    start_http1
    client, accepted = UNIXSocket.pair
    io = CountingIO.new(accepted)
    @server.http1_handler.call(io, "127.0.0.1", Tana::Request::HTTP, "")
    3.times do
      client.write("GET / HTTP/1.1\r\nHost: example.test\r\n\r\n")
      received = +""
      received << client.readpartial(4_096) until received.end_with?("hello HTTP/1.1")
      sleep 0.02
    end

    assert_operator io.empty_reads, :<=, 1
  ensure
    client&.close
  end

  def test_drain_waits_for_the_configured_time
    connection = Class.new do
      attr_reader :seconds

      def id = 1
      def going_away = nil
      def join(seconds) = @seconds = seconds
      def close = nil
    end.new
    server = Tana::Server.new(nil, Tana::Server::Config.new.tap { |config| config.goaway_delay = 0.0 })
    Tana::Server::HTTP1.enable(server)
    server.http1_handler.instance_variable_get(:@connections)[1] = connection
    server.drain
    assert_in_delta server.config.drain_timeout, connection.seconds, 1.0
  end

  def test_drain_sends_goaway_before_http1_requests_finish
    start_http1 { |config| config.goaway_delay = 0.0 }
    h2 = client
    h2.request("GET", "/")
    held = peer
    held.write("GET /hold HTTP/1.1\r\nHost: example.test\r\n\r\n")
    assert_equal "/hold", @http1_app.seen.pop(timeout: 2)

    drain = Thread.new { @server.drain }
    closed = Thread.new { h2.read_to_close }
    assert closed.join(3), "HTTP/2 connection waited for the HTTP/1 request"
    @http1_app.release
    assert_equal "released", held.read_response[2]
    assert drain.join(3)
  end

  def test_queued_request_wakes_when_inline_request_finishes
    start_http1 do |config|
      config.max_threads = 1
      config.max_queue = 2
    end

    p_hold = peer
    p_hold.write("GET /hold HTTP/1.1\r\nHost: example.test\r\n\r\n")
    assert_equal "/hold", @http1_app.seen.pop(timeout: 2)

    p_wait = peer
    waiter = Thread.new do
      p_wait.write("GET / HTTP/1.1\r\nHost: example.test\r\n\r\n")
      p_wait.read_response
    end
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 2.0
    sleep(0.01) until @server.pool.queued == 1 || Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
    assert_equal 1, @server.pool.queued

    @http1_app.release
    s1, _, b1, = p_hold.read_response
    s2, _, b2, = waiter.value
    assert_equal ["HTTP/1.1 200 OK", "released"], [s1, b1]
    assert_equal ["HTTP/1.1 200 OK", "hello HTTP/1.1"], [s2, b2]
    assert_equal 0, @server.counters.event("refused.pool")
  end
end
