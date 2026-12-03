require "support/server_helper"
require "support/tls_helper"
require "tana/server/descriptors"
require "tana/server/http1"
require "tana/server/reactor"
require "tana/server/tls"
require "tana/server/upgrade"

# Clients that stop in the middle: of a request, a WebSocket message, a TLS
# handshake or a response.
class TestClientStalls < Minitest::Test
  include TanaTest
  include TLSTest

  WS = Tana::WebSocket
  MODES = { threaded: Tana::Server, reactor: Tana::Server::Reactor }.freeze
  UPGRADE = "GET /ws HTTP/1.1\r\nHost: x\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n" \
            "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n".freeze

  def setup
    @sockets = []
    @servers = []
  end

  def teardown
    @sockets.each(&:close)
    @servers.each { |server| server.stop(1.0) }
  end

  def serve(mode, app, handler: Tana::Server::HTTP1)
    config = Tana::Server::Config.new
    config.error_handler = ->(_, _) {}
    config.goaway_delay = 0.0
    yield config if block_given?
    @server = mode.new(app, config)
    handler.enable(@server) if mode == Tana::Server
    @port = @server.listen_tcp("127.0.0.1", 0)
    @server.start
    @servers << @server
  end

  def connect
    socket = TCPSocket.new("127.0.0.1", @port)
    socket.timeout = 5
    @sockets << socket
    socket
  end

  def clock = Process.clock_gettime(Process::CLOCK_MONOTONIC)

  def eventually(message, seconds = 3.0)
    limit = clock + seconds
    until yield
      flunk(message) if clock > limit
      sleep(0.01)
    end
  end

  def event(name) = @server.counters.event(name)

  def echo
    lambda do |request, response|
      socket = response.accept_websocket(request)
      while (message = socket.read)
        socket.write(message.bytesize.to_s)
      end
      @ended << [socket.error, socket.close_code]
    end
  end

  def head(socket)
    head = +""
    head << socket.readpartial(1) until head.end_with?("\r\n\r\n")
    head
  end

  def masked(bytes, opcode = WS::BINARY) = WS.append_masked("".b, opcode, bytes, true, "\1\2\3\4".b)

  MODES.each do |label, mode|
    # The kernel resets a connection that closes with unread input, and the
    # client then loses the answer or fails in its next write.
    [
      ["Content-Type: a/b\r\nContent-Type: a/b\r\nContent-Length: 400000", "400"],
      ["Content-Length: 400000", "413"],
    ].each do |lines, status|
      define_method("test_a_refused_upload_reads_its_#{status}_#{label}") do
        serve(mode, ->(_, response) { response.deliver("ok") }) { |config| config.max_body_size = 1000 }
        socket = connect
        socket.write("POST / HTTP/1.1\r\nHost: x\r\n#{lines}\r\n\r\n")
        20.times do
          socket.write("b" * 20_000)
          sleep(0.005)
        end
        assert_includes head(socket), "HTTP/1.1 #{status} "
        # The LIMIT-BODY or the rule, and the end of the connection.
        socket.read
      end
    end

    define_method("test_a_refused_client_that_stays_is_closed_after_the_linger_#{label}") do
      serve(mode, ->(_, response) { response.deliver("ok") }) { |config| config.linger_timeout = 0.2 }
      socket = connect
      socket.write("GET / HTTP/1.1\r\nHost: x\r\nBad Name: 1\r\n\r\n")
      assert_includes head(socket), "HTTP/1.1 400 "
      eventually("the connection stayed") { @server.connection_count == 0 && @server.counters.connections_active == 0 }
    end

    define_method("test_an_unfinished_message_below_the_rate_ends_#{label}") do
      @ended = Queue.new
      serve(mode, echo) do |config|
        config.min_body_rate = 1000
        config.body_rate_period = 0.3
      end
      socket = connect
      socket.write("#{UPGRADE}\r\n")
      head(socket)
      # An idle connection has no rate.
      sleep(0.5)
      assert_empty @ended
      frame = masked("m" * 200_000)
      socket.write(frame.byteslice(0, 150_000))
      eventually("the message is not charged") { @server.body_budget.used > 80_000 }
      4.times do |i|
        sleep(0.1)
        socket.write(frame.byteslice(150_000 + i, 1))
      rescue SystemCallError
        break
      end
      assert_equal ["TIMEOUT-MESSAGE", WS::POLICY_VIOLATION], @ended.pop(timeout: 3)
      eventually("the charge stayed") { @server.body_budget.used == 0 }
    end

    define_method("test_unfinished_messages_have_a_budget_#{label}") do
      @ended = Queue.new
      serve(mode, echo) { |config| config.max_buffered_body_bytes_per_address = 200_000 }
      frame = masked("m" * 250_000)
      first = connect
      first.write("#{UPGRADE}\r\n")
      head(first)
      first.write(frame.byteslice(0, 200_000))
      eventually("the message is not charged") { @server.body_budget.used > 130_000 }
      second = connect
      second.write("#{UPGRADE}\r\n")
      head(second)
      begin
        second.write(frame.byteslice(0, 200_000))
      rescue SystemCallError
        # The server can close the connection before it has read it all.
      end
      assert_equal ["LIMIT-MESSAGE-BUFFER", WS::TRY_AGAIN_LATER], @ended.pop(timeout: 3)
      first.write(frame.byteslice(200_000, frame.bytesize))
      assert_equal "\x81\x06250000".b, first.readpartial(100)
      eventually("the finished message stayed charged") { @server.body_budget.used == 0 }
    end

    define_method("test_a_full_handshake_table_ends_the_oldest_#{label}") do
      pems = certificates
      context = Tana::Server::TLS.context(pems[:chain], pems[:key])
      config = Tana::Server::Config.new
      config.max_handshakes = 2
      @server = mode.new(->(_, response) { response.deliver("ok") }, config)
      @port = mode == Tana::Server ? Tana::Server::TLS.listen(@server, "127.0.0.1", 0, context) : @server.listen_tls("127.0.0.1", 0, context)
      @server.start
      @servers << @server
      held = Array.new(2) { connect.tap { |socket| socket.write("\x16") } }
      sleep(0.2)
      assert_equal "", (connect.read(1) || "").to_s, "a young handshake gave way"
      sleep(1.0)
      assert_equal "ok", tls_client.request("GET", "/").body
      assert_nil held[0].read(1)
      assert_equal 1, event("evicted.handshake")
      eventually("the table lost count") { event("timeout.handshake") + event("tls.handshake_failed") >= 1 }
      sleep(1.0)
      3.times { assert_equal "ok", tls_client.request("GET", "/").body }
    end
  end

  def tls_client
    raw = TCPSocket.new("127.0.0.1", @port)
    context = OpenSSL::SSL::SSLContext.new
    context.alpn_protocols = ["h2"]
    ssl = OpenSSL::SSL::SSLSocket.new(raw, context)
    ssl.sync_close = true
    ssl.connect
    client = Tana::Client.new(ssl)
    @sockets << client
    client.start
    client
  end

  def test_upgrade_over_tls_with_a_long_head
    @ended = Queue.new
    pems = certificates
    server = Tana::Server.new(echo)
    Tana::Server::Upgrade.enable(server)
    port = Tana::Server::TLS.listen(server, "127.0.0.1", 0, Tana::Server::TLS.context(pems[:chain], pems[:key]))
    server.start
    @servers << server
    ssl = OpenSSL::SSL::SSLSocket.new(TCPSocket.new("127.0.0.1", port))
    ssl.sync_close = true
    ssl.connect
    @sockets << ssl
    ssl.write("#{UPGRADE}Cookie: #{"c" * 8000}\r\n\r\n")
    assert ssl.wait_readable(3), "no answer to the handshake"
    assert_includes ssl.readpartial(100), "HTTP/1.1 101 "
  end

  def test_a_full_socket_does_not_stop_the_queue
    release = Queue.new
    app = lambda do |request, response|
      release.pop if request.path == "/hold"
      response.deliver("ok")
    end
    serve(Tana::Server, app) do |config|
      config.max_threads = 1
      config.queue_timeout = 0.2
    end
    holder = connect
    holder.write("GET /hold HTTP/1.1\r\nHost: x\r\n\r\n")
    eventually("the pool is free") { @server.pool.busy == 1 }
    # The answer to the first expired request blocks its own thread.
    blocked = Queue.new
    Tana::Server::HTTP1::Transport.class_eval do
      alias_method :plain_without_block, :plain
      define_method(:plain) do |*args|
        blocked << Thread.current if blocked.empty?
        sleep(1.0) if blocked.size == 1 && @connection.instance_variable_get(:@peer_address) && !@slept && (@slept = true)
        plain_without_block(*args)
      end
    end
    started = clock
    sockets = Array.new(3) { connect.tap { |socket| socket.write("GET / HTTP/1.1\r\nHost: x\r\n\r\n") } }
    eventually("the queue did not expire") { @server.pool.expired == 3 }
    assert_operator clock - started, :<, 0.9
    sockets.each { |socket| assert_includes head(socket), "HTTP/1.1 503 " }
  ensure
    release << true
    Tana::Server::HTTP1::Transport.class_eval do
      alias_method :plain, :plain_without_block
      remove_method :plain_without_block
    end
  end

  def test_a_slow_upload_and_a_slow_download_are_progress
    app = lambda do |request, response|
      if request.request_method == "POST"
        response.deliver(request.body.read_all.bytesize.to_s)
      else
        response.write("d" * 3_000_000)
      end
    end
    serve(Tana::Server, app) do |config|
      config.stream_request_bodies = true
      config.body_buffer_limit = 10
      config.stuck_after = 1.0
      config.send_buffer_size = 8192
    end
    upload = connect
    upload.write("POST / HTTP/1.1\r\nHost: x\r\nContent-Length: 2000\r\n\r\n")
    download = Socket.new(:INET, :STREAM)
    @sockets << download
    download.setsockopt(:SOCKET, :RCVBUF, 8192)
    download.connect(Socket.sockaddr_in(@port, "127.0.0.1"))
    download.write("GET / HTTP/1.1\r\nHost: x\r\n\r\n")
    20.times do
      upload.write("u" * 100)
      sleep(0.1)
      download.readpartial(100_000) while download.wait_readable(0)
      refute_predicate @server.pool, :stuck?
    end
    assert_includes head(upload), "HTTP/1.1 200 "
  end

  def test_a_small_file_is_closed_before_the_response_waits
    serve(Tana::Server::Reactor, ->(request, response) { response.send_file(__FILE__, request: request, chunk_size: 1_000_000) })
    client = Tana::Client.tcp("127.0.0.1", @port)
    @sockets << client
    client.start
    client.send_frame(Tana::HTTP2::Frame::SETTINGS, 0, 0, [Tana::HTTP2::Frame::SETTINGS_INITIAL_WINDOW_SIZE, 0].pack("nN"))
    client.send_headers(1, [[":method", "GET"], [":scheme", "http"], [":authority", "x"], [":path", "/"]], true)
    eventually("no response waits") { event("response.deferred") == 1 }
    GC.start
    open = ObjectSpace.each_object(File).reject(&:closed?).map(&:path)
    refute_includes open, __FILE__
  end

  def test_max_connections_fits_the_descriptor_limit
    limits = [1024, 1024]
    calls = []
    process = Process.singleton_class
    process.alias_method(:getrlimit_before, :getrlimit)
    process.alias_method(:setrlimit_before, :setrlimit)
    process.define_method(:getrlimit) { |_| limits.dup }
    process.define_method(:setrlimit) { |_, soft, hard| calls << [soft, hard] }
    config = Tana::Server::Config.new
    warning = Tana::Server::Descriptors.fit(config)
    assert_includes warning, "the descriptor limit is 1024; max_connections lowered from 4096 to 928"
    assert_equal [928, 464], [config.max_connections, config.max_connections_per_address]
    assert_empty calls.reject { |soft, _| soft == 1024 }

    limits.replace([1024, 1_000_000])
    calls.clear
    config = Tana::Server::Config.new
    assert_nil Tana::Server::Descriptors.fit(config, reactor: true)
    assert_equal [[4096 + 64 + 8192, 1_000_000]], calls
    assert_equal 4096, config.max_connections
  ensure
    process.alias_method(:getrlimit, :getrlimit_before)
    process.alias_method(:setrlimit, :setrlimit_before)
    process.remove_method(:getrlimit_before, :setrlimit_before)
  end

  def test_tunnels_that_do_not_read_do_not_delay_the_stop
    [[Tana::Server, Tana::Server::Upgrade], [Tana::Server, Tana::Server::HTTP1], [Tana::Server::Reactor, nil]].each do |mode, handler|
      writing = Queue.new
      app = lambda do |request, response|
        socket = response.accept_websocket(request)
        writing << true
        100.times { socket.write_binary("w" * 1_000_000) }
      end
      serve(mode, app, handler: handler) { |config| config.write_timeout = 20.0 }
      8.times do
        client = connect
        client.write("#{UPGRADE}\r\n")
        writing.pop(timeout: 3)
      end
      sleep(0.2)
      started = clock
      @server.stop(1.0)
      assert_operator clock - started, :<, 3.0, "#{mode} #{handler}"
    end
  end

  # The responses past the share of an address wait on app threads.
  def test_an_address_past_its_response_budget_does_not_keep_the_pool
    app = ->(request, response) { response.deliver(request.path == "/big" ? "b" * 1_000_000 : "ok") }
    serve(Tana::Server, app) do |config|
      config.proxy = Tana::Server::Proxy.new(Tana::Server::Proxy::X_FORWARDED_FOR, ["127.0.0.1"])
      config.max_buffered_response_bytes_per_address = 4_000_000
      config.max_threads = 8
      config.send_buffer_size = 16_384
    end
    60.times do
      socket = Socket.new(:INET, :STREAM)
      @sockets << socket
      socket.setsockopt(:SOCKET, :RCVBUF, 4096)
      socket.connect(Socket.sockaddr_in(@port, "127.0.0.1"))
      socket.write("GET /big HTTP/1.1\r\nHost: x\r\nX-Forwarded-For: 10.0.0.1\r\n\r\n")
    end
    eventually("the attacker got no thread") { event("response.deferred") >= 3 }
    started = clock
    20.times do
      socket = connect
      socket.write("GET / HTTP/1.1\r\nHost: x\r\nX-Forwarded-For: 10.0.0.2\r\nConnection: close\r\n\r\n")
      assert_includes socket.read, "HTTP/1.1 200 "
    end
    assert_operator clock - started, :<, 3.0
    assert_operator event("limit.output_wait"), :>, 20
  end

  def test_active_stream_longer_than_stuck_after_stays_healthy
    stop_stream = false
    app = lambda do |_request, response|
      response["content-type"] = "text/event-stream"
      until stop_stream
        response.write("data: tick\n\n")
        sleep(0.05)
      end
    rescue Tana::Error
      nil
    end
    serve(Tana::Server, app) do |config|
      config.stuck_after = 0.25
      config.health_path = "/up"
    end

    stream_sock = connect
    stream_sock.write("GET /events HTTP/1.1\r\nHost: x\r\n\r\n")
    deadline = clock + 0.45
    while clock < deadline
      stream_sock.read_nonblock(4096, exception: false)
      sleep(0.05)
    end

    refute @server.pool.stuck?, "active SSE stream making write progress marked pool as stuck"
    assert @server.healthy?, "active SSE stream marked server unhealthy"
  ensure
    stop_stream = true
  end
end
