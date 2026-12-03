require "test_helper"
require "support/tls_helper"
require "socket"
require "timeout"
require "tmpdir"
require "tana/client"
require "tana/http1/chunked"
require "tana/rack"
require "tana/server/reactor"
require "tana/server/scheduler"
require "tana/server/tls"
require "tana/websocket"
require "tana/websocket/decoder"

class TestServerReactor < Minitest::Test
  include TanaTest
  include TLSTest

  SAMPLE_KEY = "dGhlIHNhbXBsZSBub25jZQ==".freeze
  SAMPLE_ACCEPT = "s3pPLMBiTxaQ9kYGzzhZRbK+xOo=".freeze
  WS = Tana::WebSocket
  Decoder = Tana::WebSocket::Decoder

  class ReactorApp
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
        response.write("chunk1-")
        sleep(0.01)
        response.write("chunk2")
        response.trailers.add("x-done", "yes")
        response.finish
      when "/sleep"
        sleep(0.05)
        response["content-type"] = "text/plain"
        response.deliver("awake #{request.http_version}")
      when "/ws"
        socket = response.accept_websocket(request)
        while (msg = socket.read)
          socket.write("ws:#{msg}")
        end
      when "/early"
        hints = Tana::Fields.new(Tana::HTTP2::HPACK::Block.new)
        hints.add("link", "</app.css>; rel=preload; as=style")
        response.informational(103, hints)
        response.deliver("ok")
      when "/stall"
        response.deliver("s" * 2_000_000)
      else
        response.status = 404
        response.deliver("not found")
      end
    end
  end

  def setup
    @dir = Dir.mktmpdir("tana-reactor-test")
    @path = File.join(@dir, "server.sock")
    @errors = []
    @clients = []
    @sockets = []
    @server = nil
  end

  def teardown
    @clients.each do |c|
      c.close
    rescue IOError, SystemCallError
      nil
    end
    @sockets.each do |s|
      s.close
    rescue IOError, SystemCallError
      nil
    end
    @server&.stop(2.0)
    FileUtils.remove_entry(@dir) if @dir && Dir.exist?(@dir)
  end

  def start_reactor(app = ReactorApp.new, &block)
    config = Tana::Server::Config.new
    config.health_path = "/up"
    config.error_handler = lambda { |error, context| @errors << "#{context}: #{error.message}" }
    block&.call(config)
    @server = Tana::Server::Reactor.new(app, config)
    @server.listen_unix(@path)
    @server.start
  end

  def h2_client
    c = Tana::Client.unix(@path, timeout: 5.0)
    c.start
    @clients << c
    c
  end

  def h1_socket
    s = UNIXSocket.new(@path)
    s.timeout = 5
    @sockets << s
    s
  end

  def read_h1(socket, buf)
    until (idx = buf.byteindex("\r\n\r\n"))
      buf.append_as_bytes(socket.readpartial(16_384))
    end
    head = buf.byteslice(0, idx)
    buf.bytesplice(0, idx + 4, "")
    lines = head.split("\r\n")
    status = lines.shift
    fields = {}
    lines.each do |line|
      k, v = line.split(": ", 2)
      fields[k.downcase] = v
    end
    code = status.split(" ")[1].to_i
    return [status, fields, "", nil] if code < 200 || code == 204 || code == 304

    if fields["transfer-encoding"] == "chunked"
      dec = Tana::HTTP1::Chunked.new
      body = String.new(encoding: Encoding::BINARY)
      until dec.done?
        buf.append_as_bytes(socket.readpartial(16_384)) if buf.empty?
        n = dec.feed(buf)
        buf.bytesplice(0, n, "") if n > 0
        piece = dec.take_data
        body.append_as_bytes(piece) unless piece.empty?
      end
      [status, fields, body, dec.trailers]
    else
      want = fields["content-length"].to_i
      buf.append_as_bytes(socket.readpartial(16_384)) while buf.bytesize < want
      body = buf.byteslice(0, want)
      buf.bytesplice(0, want, "")
      [status, fields, body, nil]
    end
  end

  def test_cluster_accepts_give_ready_connections_a_turn
    config = Tana::Server::Config.new
    config.worker_id = 0
    config.selector = :select
    pending = Queue.new
    app = lambda do |_request, response|
      pending << @server.connection_count
      response.deliver("ok")
    end
    @server = Tana::Server::Reactor.new(app, config)
    @server.listen_unix(@path)
    clients = Array.new(3) { h1_socket }
    clients.each { |io| io.write("GET / HTTP/1.1\r\nHost: example.test\r\n\r\n") }
    @server.start
    clients.each { |io| assert_equal "ok", read_h1(io, binary(""))[2] }
    assert_equal 1, pending.pop(timeout: 1)
  end

  def test_cluster_batches_only_after_the_previous_connection_finishes
    config = Tana::Server::Config.new
    config.worker_id = 0
    config.selector = :select
    counts = Queue.new
    app = lambda do |_request, response|
      counts << @server.connection_count
      response.deliver("ok")
    end
    @server = Tana::Server::Reactor.new(app, config)
    @server.listen_unix(@path)
    clients = Array.new(5) { h1_socket }
    clients.each { |io| io.write("GET / HTTP/1.1\r\nHost: example.test\r\nConnection: close\r\n\r\n") }
    @server.start
    clients.each { |io| assert_equal "ok", read_h1(io, binary(""))[2] }
    assert_equal [1, 2, 1, 2, 1], Array.new(5) { counts.pop(timeout: 1) }
  end

  def test_scheduler_runs_concurrent_sleeps_and_io
    t = Thread.new do
      sched = Tana::Server::Scheduler.new
      Fiber.set_scheduler(sched)
      done = 0
      r, w = IO.pipe
      got = nil
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      32.times do
        Fiber.schedule do
          sleep(0.03)
          done += 1
        end
      end
      Fiber.schedule do
        r.wait_readable(1.0)
        got = r.read_nonblock(4)
      end
      Fiber.schedule do
        sleep(0.01)
        w.write_nonblock("ping")
        w.close
      end
      sched.run
      elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
      r.close
      Fiber.set_scheduler(nil)
      [done, got, elapsed]
    end

    done, got, elapsed = t.value
    assert_equal 32, done
    assert_equal "ping", got
    assert_operator elapsed, :<, 0.25, "scheduler serialized sleeps"
  end

  def test_idle_http1_connections_release_request_state
    transports = Queue.new
    start_reactor(lambda do |request, response|
      response.deliver(request.path)
      transports << response.instance_variable_get(:@transport)
    end)
    sockets = [h1_socket, h1_socket]
    2.times do |round|
      sockets.each_with_index do |socket, index|
        path = "/#{round}/#{index}"
        socket.write("GET #{path} HTTP/1.1\r\nHost: localhost\r\n\r\n")
        assert_equal path, read_h1(socket, +"".b)[2]
        transport = transports.pop(timeout: 2)
        state = Queue.new
        @server.post_on_reactor do
          connection = transport.instance_variable_get(:@connection)
          state << [connection.instance_variable_get(:@parser), transport.fields]
        end
        parser, fields = state.pop(timeout: 2)
        assert_nil parser
        assert_same Tana::Server::HTTP1::BaseTransport::EMPTY_FIELDS, fields
      end
    end
  end

  def test_idle_http1_connection_releases_the_inline_body
    buffers = Queue.new
    start_reactor(lambda do |request, response|
      response.deliver(request.path == "/big" ? "a" * 16_000 : "ok")
      buffers << response.instance_variable_get(:@transport).instance_variable_get(:@out)
    end)
    socket = h1_socket
    socket.write("GET /big HTTP/1.1\r\nHost: localhost\r\n\r\n")
    assert_equal 16_000, read_h1(socket, +"".b)[2].bytesize
    out = buffers.pop(timeout: 2)
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 1
    sleep 0.01 until out.empty? || Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline
    assert_equal 0, out.bytesize
    socket.write("GET / HTTP/1.1\r\nHost: localhost\r\n\r\n")
    assert_equal "ok", read_h1(socket, +"".b)[2]
  end

  def test_http1_keep_alive_chunked_trailers_and_early_hints
    start_reactor
    s = h1_socket
    buf = String.new(encoding: Encoding::BINARY)

    s.write("GET / HTTP/1.1\r\nHost: example.test\r\n\r\n")
    st, f, body, = read_h1(s, buf)
    assert_equal ["HTTP/1.1 200 OK", "hello HTTP/1.1", "14"], [st, body, f["content-length"]]

    s.write("POST /echo HTTP/1.1\r\nHost: example.test\r\nTransfer-Encoding: chunked\r\n\r\n5\r\nhello\r\n0\r\nX-Check: 7\r\n\r\n")
    st2, f2, body2, = read_h1(s, buf)
    assert_equal ["HTTP/1.1 200 OK", "hello", "7"], [st2, body2, f2["x-trailer"]]

    s.write("GET /stream HTTP/1.1\r\nHost: example.test\r\n\r\n")
    st3, f3, body3, trailers3 = read_h1(s, buf)
    assert_equal ["HTTP/1.1 200 OK", "chunked", "chunk1-chunk2", "yes"], [st3, f3["transfer-encoding"], body3, trailers3["x-done"]]

    s.write("GET /early HTTP/1.1\r\nHost: example.test\r\n\r\n")
    st103, f103, = read_h1(s, buf)
    assert_equal ["HTTP/1.1 103 Early Hints", "</app.css>; rel=preload; as=style"], [st103, f103["link"]]
    st4, _, body4, = read_h1(s, buf)
    assert_equal ["HTTP/1.1 200 OK", "ok"], [st4, body4]

    s.write("GET /up HTTP/1.1\r\nHost: example.test\r\nConnection: close\r\n\r\n")
    st5, _, body5, = read_h1(s, buf)
    assert_equal ["HTTP/1.1 200 OK", "ok\n"], [st5, body5]
  end

  def test_http2_multiplexed_streams_and_trailers_on_same_listener
    start_reactor
    c = h2_client
    r1 = c.request("GET", "/")
    assert_equal [200, "hello HTTP/2"], [r1.status, r1.body]

    r2 = c.request("POST", "/echo", [], "payload")
    assert_equal [200, "payload", "7"], [r2.status, r2.body, r2.fields["x-length"]]

    r3 = c.request("GET", "/stream")
    assert_equal [200, "chunk1-chunk2", "yes"], [r3.status, r3.body, r3.trailers["x-done"]]

    r4 = c.request("GET", "/up")
    assert_equal [200, "ok\n"], [r4.status, r4.body]
  end

  def test_high_concurrency_sleeping_requests_run_concurrently
    # 64 concurrent 50ms sleeps on a single reactor thread finish in ~50-150ms,
    # well below the 200ms+ required by a 16-thread pool.
    start_reactor { |config| config.max_threads = 4 }
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    threads = Array.new(64) do
      Thread.new do
        s = UNIXSocket.new(@path)
        s.timeout = 5
        begin
          s.write("GET /sleep HTTP/1.1\r\nHost: example.test\r\nConnection: close\r\n\r\n")
          reply = s.read
          assert_includes reply, "awake HTTP/1.1"
        ensure
          s.close
        end
      end
    end
    threads.each(&:join)
    elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started

    assert_operator elapsed, :<, 0.5, "64 concurrent sleeps took #{elapsed.round(3)}s"
  end

  def test_http2_concurrent_sleeping_streams_on_one_connection
    start_reactor
    c = h2_client
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    32.times do |i|
      id = (i * 2) + 1
      c.send_headers(id, [[":method", "GET"], [":scheme", "http"], [":authority", "localhost"], [":path", "/sleep"]], true)
    end
    done = 0
    while done < 32
      type = c.read_frame
      break if type < 0

      c.handle
      done += 1 if type == Tana::HTTP2::Frame::DATA && (c.frame_flags & Tana::HTTP2::Frame::FLAG_END_STREAM) != 0
    end
    elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started

    assert_equal 32, done
    assert_operator elapsed, :<, 0.4, "32 multiplexed H2 sleeps took #{elapsed.round(3)}s"
  end

  def test_websocket_over_http1_and_http2
    start_reactor

    # HTTP/1.1 WebSocket upgrade
    s = h1_socket
    buf = String.new(encoding: Encoding::BINARY)
    s.write(
      "GET /ws HTTP/1.1\r\nHost: example.test\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n" \
      "Sec-WebSocket-Key: #{SAMPLE_KEY}\r\nSec-WebSocket-Version: 13\r\n\r\n",
    )
    st, f, = read_h1(s, buf)
    assert_equal ["HTTP/1.1 101 Switching Protocols", SAMPLE_ACCEPT], [st, f["sec-websocket-accept"]]
    mask = "\x37\xfa\x21\x3d".b
    s.write(WS.append_masked(String.new(encoding: Encoding::BINARY), WS::TEXT, "hi", true, mask))
    dec = Decoder.new(65_536, false)
    dec.feed(buf) unless buf.empty?
    ev = dec.next_event
    while ev == Decoder::NONE
      dec.feed(s.readpartial(4096))
      ev = dec.next_event
    end
    assert_equal [Decoder::TEXT_MESSAGE, "ws:hi"], [ev, dec.payload]
    s.write(WS.append_masked(String.new(encoding: Encoding::BINARY), WS::CLOSE, "\x03\xe8".b, true, mask))

    # HTTP/2 extended CONNECT WebSocket
    c = h2_client
    c.send_headers(
      1,
      [
        [":method", "CONNECT"],
        [":protocol", "websocket"],
        [":scheme", "http"],
        [":authority", "example.test"],
        [":path", "/ws"],
        ["sec-websocket-version", "13"],
      ],
      false,
    )
    frame_type = c.read_frame
    while frame_type != Tana::HTTP2::Frame::HEADERS && frame_type >= 0
      c.handle
      frame_type = c.read_frame
    end
    c.handle
    assert_equal Tana::HTTP2::Frame::HEADERS, frame_type
    c.send_data(1, WS.append_masked(String.new(encoding: Encoding::BINARY), WS::TEXT, "h2ws", true, mask), false)
    dec2 = Decoder.new(65_536, false)
    ev2 = Decoder::NONE
    while ev2 == Decoder::NONE
      t = c.read_frame
      break if t < 0

      c.handle
      if t == Tana::HTTP2::Frame::DATA
        dec2.feed(c.frame_payload)
        ev2 = dec2.next_event
      end
    end
    assert_equal [Decoder::TEXT_MESSAGE, "ws:h2ws"], [ev2, dec2.payload]
    c.send_data(1, WS.append_masked(String.new(encoding: Encoding::BINARY), WS::CLOSE, "\x03\xe8".b, true, mask), true)
  end

  def test_rack_adapter_over_reactor
    rack_app = lambda do |env|
      [200, { "content-type" => "text/plain" }, ["#{env["SERVER_PROTOCOL"]} #{env["PATH_INFO"]}"]]
    end
    start_reactor(Tana::Rack::Adapter.new(rack_app))

    s = h1_socket
    buf = String.new(encoding: Encoding::BINARY)
    s.write("GET /rack HTTP/1.1\r\nHost: example.test\r\nConnection: close\r\n\r\n")
    st, _, body, = read_h1(s, buf)
    assert_equal ["HTTP/1.1 200 OK", "HTTP/1.1 /rack"], [st, body]

    r = h2_client.request("GET", "/rack")
    assert_equal [200, "HTTP/2 /rack"], [r.status, r.body]
  end

  def test_max_connections_and_write_timeout
    start_reactor do |config|
      config.max_connections = 2
      config.send_buffer_size = 8_192
      config.write_timeout = 0.15
    end

    c1 = h2_client
    c2 = h2_client
    assert_equal 200, c1.request("GET", "/").status
    assert_equal 200, c2.request("GET", "/").status

    extra = h1_socket
    assert_equal "", extra.read
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 2.0
    sleep(0.01) until @server.counters.event("refused.connection") == 1 || Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
    assert_equal 1, @server.counters.event("refused.connection")

    c1.close
    c2.close
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 2.0
    sleep(0.01) until @server.connection_count == 0 || Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline

    stalled = h1_socket
    stalled.write("GET /stall HTTP/1.1\r\nHost: example.test\r\n\r\n")
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 2.0
    sleep(0.01) until @server.counters.event("timeout.write") >= 1 || Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
    assert_operator @server.counters.event("timeout.write"), :>=, 1
  end

  def test_tls_serves_http2_and_http1_with_alpn
    app = Class.new do
      def call(request, response)
        response["content-type"] = "text/plain"
        response.deliver("#{request.http_version} #{request.hop_scheme} #{request.path}")
      end
    end.new
    config = Tana::Server::Config.new
    config.error_handler = lambda { |error, context| @errors << "#{context}: #{error.message}" }
    @server = Tana::Server::Reactor.new(app, config)
    pems = certificates
    server_ctx = Tana::Server::TLS.context(pems[:chain], pems[:key])
    port = @server.listen_tls("127.0.0.1", 0, server_ctx)
    @server.start

    tls_connect = lambda do |alpn|
      ctx = OpenSSL::SSL::SSLContext.new
      ctx.verify_mode = OpenSSL::SSL::VERIFY_PEER
      store = OpenSSL::X509::Store.new
      store.add_cert(pems[:ca])
      ctx.cert_store = store
      ctx.alpn_protocols = alpn
      raw = TCPSocket.new("127.0.0.1", port)
      raw.timeout = 5.0
      ssl = OpenSSL::SSL::SSLSocket.new(raw, ctx)
      ssl.hostname = "localhost"
      ssl.sync_close = true
      @sockets << ssl
      ssl.connect
      ssl
    end

    ssl_h2 = tls_connect.call(["h2"])
    assert_equal "h2", ssl_h2.alpn_protocol
    c = Tana::Client.new(ssl_h2, timeout: 5.0)
    c.start
    @clients << c
    r = c.request("GET", "/tls-h2")
    assert_equal [200, "HTTP/2 https /tls-h2"], [r.status, r.body]

    ssl_h1 = tls_connect.call(["http/1.1"])
    assert_equal "http/1.1", ssl_h1.alpn_protocol
    ssl_h1.write("GET /tls-h1 HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n")
    buf = String.new(encoding: Encoding::BINARY)
    st, _, body, = read_h1(ssl_h1, buf)
    assert_equal ["HTTP/1.1 200 OK", "HTTP/1.1 https /tls-h1"], [st, body]
    assert_empty @errors
  end

  def test_reactor_reuses_external_fiber_scheduler
    config = Tana::Server::Config.new
    config.error_handler = lambda { |error, context| @errors << "#{context}: #{error.message}" }
    reactor = Tana::Server::Reactor.new(ReactorApp.new, config)
    reactor.listen_unix(@path)

    result = Thread.new do
      external = Tana::Server::Scheduler.new
      Fiber.set_scheduler(external)
      reactor.run
      same = reactor.scheduler.equal?(external)
      got = nil
      Fiber.schedule do
        s = UNIXSocket.new(@path)
        begin
          s.write("GET / HTTP/1.1\r\nHost: example.test\r\nConnection: close\r\n\r\n")
          buf = String.new(encoding: Encoding::BINARY)
          until (idx = buf.byteindex("\r\n\r\n"))
            s.wait_readable(5.0)
            buf.append_as_bytes(s.read_nonblock(4096))
          end
          got = buf.byteslice(idx + 4, buf.bytesize - idx - 4)
        ensure
          s.close
        end
        reactor.stop(2.0)
      end
      external.run
      Fiber.set_scheduler(nil)
      [same, got]
    end.value

    assert_equal [true, "hello HTTP/1.1"], result
  end

  class MinimalScheduler
    def initialize
      @loop = Tana::Server::Scheduler.new
    end

    def fiber(...) = @loop.fiber(...)
    def io_wait(...) = @loop.io_wait(...)
    def kernel_sleep(...) = @loop.kernel_sleep(...)
    def block(...) = @loop.block(...)
    def unblock(...) = @loop.unblock(...)
    def fiber_interrupt(...) = @loop.fiber_interrupt(...)
    def run = @loop.run
    def close = @loop.close
  end

  def test_external_scheduler_cross_thread_enqueue_and_stop
    waiting = Queue.new
    release = Queue.new
    app = lambda do |request, response|
      ws = response.accept_websocket(request)
      Fiber.schedule do
        Fiber.blocking do
          waiting << ws
          release.pop(timeout: 2)
        end
      end
      ws.read
    end
    reactor = Tana::Server::Reactor.new(app)
    reactor.listen_unix(@path)
    thread = Thread.new do
      scheduler = MinimalScheduler.new
      Fiber.set_scheduler(scheduler)
      reactor.run
      scheduler.run
    ensure
      Fiber.set_scheduler(nil)
    end
    socket = h1_socket
    socket.write(
      "GET /ws HTTP/1.1\r\nHost: x\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n" \
      "Sec-WebSocket-Key: #{SAMPLE_KEY}\r\nSec-WebSocket-Version: 13\r\n\r\n",
    )
    assert_includes socket.gets("\r\n\r\n"), "101 Switching Protocols"
    ws = waiting.pop(timeout: 2)
    assert ws
    assert ws.enqueue("hello")
    refute socket.wait_readable(0)
    release << true
    assert socket.wait_readable(1)
    assert_equal "\x81\x05hello".b, socket.read(7)
  ensure
    release.close
    socket&.close
    reactor.stop
    assert thread.join(2)
    refute File.exist?(@path)
  end

  def test_reactor_watchdog_observes_stalls_and_thread_exit
    start_reactor { |config| config.stuck_after = 0.05 }
    sleep(0.1)
    refute @server.pool.stuck?
    blocked = Queue.new
    release = Queue.new
    @server.scheduler.post do
      Fiber.blocking do
        blocked << true
        release.pop(timeout: 2)
      end
    end
    assert blocked.pop(timeout: 1)
    sleep(0.1)
    assert @server.pool.stuck?
    release << true
    assert_equal 200, h2_client.request("GET", "/").status
    refute @server.pool.stuck?
    assert @server.instance_variable_get(:@thread).kill.join(2)
    assert @server.pool.stuck?
    refute @server.healthy?
  ensure
    release&.close
  end

  def test_timer_pool_handles_concurrent_sleep_and_cancel_cycles
    t = Thread.new do
      sched = Tana::Server::Scheduler.new
      Fiber.set_scheduler(sched)
      completed = 0
      40.times do |i|
        Fiber.schedule do
          4.times do
            sleep(0.002 + (i % 5) * 0.001)
            completed += 1
          end
        end
      end
      sched.run
      Fiber.set_scheduler(nil)
      completed
    end

    assert_equal 160, t.value
  end

  def test_pending_prefaces_reserve_slots
    start_reactor { |config| config.max_connections = 1 }
    first = h1_socket
    extra = h1_socket
    assert extra.wait_readable(1)
    assert_equal "", extra.read
    assert_equal 1, @server.connection_count
    assert_equal 1, @server.counters.event("refused.connection")
    first.close
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 1
    sleep(0.01) while @server.connection_count > 0 && Process.clock_gettime(Process::CLOCK_MONOTONIC) < deadline
    assert_equal 200, h2_client.request("GET", "/").status
  end

  def test_tls_handshake_limit
    config = Tana::Server::Config.new
    config.max_handshakes = 1
    @server = Tana::Server::Reactor.new(ReactorApp.new, config)
    pems = certificates
    port = @server.listen_tls("127.0.0.1", 0, Tana::Server::TLS.context(pems[:chain], pems[:key]))
    @server.start
    @sockets << TCPSocket.new("127.0.0.1", port)
    extra = TCPSocket.new("127.0.0.1", port)
    @sockets << extra
    assert extra.wait_readable(1)
    assert_equal "", extra.read
    assert_equal 1, @server.counters.event("refused.handshake")
    @sockets.first.close
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 1
    sleep(0.01) while @server.connection_count > 0 && Process.clock_gettime(Process::CLOCK_MONOTONIC) < deadline
    assert_equal 0, @server.connection_count
    @sockets << TCPSocket.new("127.0.0.1", port)
    refute @sockets.last.wait_readable(0.05)
    @server.stop(1)
    assert_equal 0, @server.connection_count
  end

  def test_stop_accepting_leaves_existing_connections_usable
    start_reactor
    socket = h1_socket
    request = "GET /up HTTP/1.1\r\nHost: example.test\r\n\r\n"
    socket.write(request)
    assert_equal "HTTP/1.1 200 OK", read_h1(socket, binary(""))[0]
    @server.stop_accepting
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 2
    sleep(0.01) while File.exist?(@path) && Process.clock_gettime(Process::CLOCK_MONOTONIC) < deadline
    refute File.exist?(@path)
    socket.write(request)
    assert_equal "HTTP/1.1 200 OK", read_h1(socket, binary(""))[0]
    assert_empty @errors
  end

  def test_drain_closes_idle_listener
    start_reactor { |config| config.goaway_delay = 1.1 }
    @server.drain
    refute File.exist?(@path)
    UNIXServer.open(@path) { |socket| refute socket.closed? }
  end

  def test_drain_waits_for_response_and_releases_idle_connections
    started = Queue.new
    app = lambda do |_, response|
      started << true
      wait_until { @server.stopping? }
      response.deliver("done")
    end
    start_reactor(app) { |config| config.goaway_delay = 0.1 }
    idle = h1_socket
    busy = h1_socket
    busy.write("GET / HTTP/1.1\r\nHost: x\r\n\r\n")
    assert started.pop(timeout: 1)
    @server.drain
    assert_equal "done", busy.read.split("\r\n\r\n", 2).last
    assert_empty idle.read
    assert_equal 0, @server.connection_count
    UNIXServer.open(@path) { |socket| refute socket.closed? }
  end

  def test_http2_flush_nonblock_coalesces_scheduled_flush_fibers
    blocked_io = Object.new
    def blocked_io.write_nonblock(*, **) = :wait_writable
    def blocked_io.close = nil

    reactor = Tana::Server::Reactor.new(->(_, res) { res.deliver("ok") }, Tana::Server::Config.new)
    session = Tana::Server::Reactor::HTTP2Session.new(reactor, blocked_io, "127.0.0.1", "http", 1, "".b)
    session.instance_variable_set(:@pending, "pending_bytes".b)

    scheduled = 0
    queued_sched = Tana::Server::Scheduler.new
    queued_sched.define_singleton_method(:fiber) do |&blk|
      scheduled += 1
      Fiber.new(blocking: false, &blk)
    end
    Fiber.set_scheduler(queued_sched)
    begin
      5.times { session.flush_nonblock }
    ensure
      Fiber.set_scheduler(nil)
      queued_sched.shutdown
    end
    assert_equal 1, scheduled, "5 flush_nonblock calls spawned #{scheduled} redundant flush fibers"
  end

  def test_websocket_ping_from_background_thread_flushes_instead_of_slow_consumer
    ws_ready = Queue.new
    done = Queue.new
    app = lambda do |req, res|
      res.websocket_max_pending_bytes = 4
      ws = res.accept_websocket(req)
      ws_ready << ws
      ws.read
      done << ws.error
    end
    start_reactor(app)
    c = h2_client
    c.send_headers(
      1,
      [[":method", "CONNECT"], [":protocol", "websocket"], [":scheme", "http"], [":authority", "x"], [":path", "/ws"], ["sec-websocket-version", "13"]],
      false,
    )
    ws = ws_ready.pop(timeout: 2.0)
    assert ws

    Thread.new { ws.ping("hello") }.join(1.0)
    c.send_data(1, "\x88\x80\x00\x00\x00\x00".b, true)
    err = done.pop(timeout: 1.0)
    assert_equal "", err.to_s, "ws.ping from background thread falsely triggered #{err} instead of flushing on reactor"
  end

  def test_call_on_reactor_does_not_hang_after_stop_on_external_scheduler
    config = Tana::Server::Config.new
    config.goaway_delay = 0.0
    reactor = Tana::Server::Reactor.new(->(_, res) { res.deliver("ok") }, config)
    reactor.listen_unix(@path)
    owner_hold = Queue.new
    run_done = Queue.new
    owner = Thread.new do
      ext_sched = Tana::Server::Scheduler.new
      Fiber.set_scheduler(ext_sched)
      ext_sched.fiber do
        reactor.run
        run_done << true
      end
      ext_sched.fiber do
        sleep(0.02)
        reactor.stop(0.1)
      end
      ext_sched.run
      Fiber.set_scheduler(nil)
      owner_hold.pop
    end

    assert run_done.pop(timeout: 2.0), "external-scheduler reactor.run did not return after stop"
    Timeout.timeout(0.35) do
      assert_raises(Tana::Error) { reactor.call_on_reactor { :noop } }
    end
  rescue Timeout::Error
    flunk "Reactor#call_on_reactor hung infinitely after stop on external Fiber.scheduler"
  ensure
    owner_hold << true if owner_hold
    owner&.join(1.0)
  end

  def test_external_scheduler_stop_enforces_timeout_on_active_connection
    entered = Queue.new
    config = Tana::Server::Config.new
    config.goaway_delay = 0.0
    config.error_handler = ->(_, _) {}
    app = lambda do |req, res|
      ws = res.accept_websocket(req)
      ws.close_timeout = 3.0
      entered << true
      ws.read
    end
    reactor = Tana::Server::Reactor.new(app, config)
    reactor.listen_unix(@path)

    owner = Thread.new do
      ext_sched = Tana::Server::Scheduler.new
      Fiber.set_scheduler(ext_sched)
      reactor.run
      ext_sched.run
    ensure
      Fiber.set_scheduler(nil)
    end

    wait_until { File.socket?(@path) }
    sock = h1_socket
    sock.write(
      "GET /ws HTTP/1.1\r\nHost: x\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n" \
      "Sec-WebSocket-Key: #{SAMPLE_KEY}\r\nSec-WebSocket-Version: 13\r\n\r\n",
    )
    assert entered.pop(timeout: 2.0), "WebSocket did not open on external-scheduler reactor"

    t0 = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    reactor.stop(0.15)
    assert owner.join(0.8), "Reactor#stop(0.15) on external scheduler did not force-close active connection and command queue within timeout"
    assert_operator Process.clock_gettime(Process::CLOCK_MONOTONIC) - t0, :<, 0.8
    refute reactor.alive?, "Reactor remained alive? after external-scheduler stop"
  ensure
    sock&.close
    owner&.join(3.5)
  end
end
