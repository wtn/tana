require "support/server_helper"
require "objspace"
require "timeout"
require "tana/server/http1"
require "tana/server/reactor"

class TestDeferredResponses < Minitest::Test
  include ServerTest

  BODY = Random.new(1).bytes(3_000_000).freeze
  OVERHEAD = Tana::Server::DeferredResponses::DEFER_OVERHEAD
  HEADERS = [[":method", "GET"], [":scheme", "http"], [":authority", "x"]].freeze

  class SlowApp
    def call(request, response)
      case request.path
      when "/whole" then response.deliver(BODY)
      when "/small" then response.deliver("x" * 100)
      when "/stream" then 100.times { response.write("x" * 65_536) }
      else response.deliver("ok")
      end
    end
  end

  class Log
    attr_reader :lines

    def initialize = @lines = Queue.new
    def log(line) = @lines << line
  end

  def with_server
    config = Tana::Server::Config.new
    config.error_handler = ->(_, _) {}
    config.max_threads = 4
    config.goaway_delay = 0.0
    config.access_log = @log = Log.new
    yield config if block_given?
    @server = Tana::Server.new(SlowApp.new, config)
    Tana::Server::HTTP1.enable(@server)
    @port = @server.listen_tcp("127.0.0.1", 0)
    @server.start
    @sockets = []
  end

  def teardown
    @sockets&.each(&:close)
    @server&.stop(1.0)
  end

  # The charge for count deferred responses of 100 bytes.
  def waiting(count) = count * (100 + OVERHEAD)

  def h1(path)
    socket = TCPSocket.new("127.0.0.1", @port)
    socket.timeout = 5
    @sockets << socket
    socket.write("GET #{path} HTTP/1.1\r\nHost: x\r\n\r\n")
    socket
  end

  def zero_window(paths)
    client = Tana::Client.tcp("127.0.0.1", @port)
    @sockets << client
    client.start
    client.send_frame(Frame::SETTINGS, 0, 0, [Frame::SETTINGS_INITIAL_WINDOW_SIZE, 0].pack("nN"))
    paths.each_with_index { |path, i| client.send_headers((i * 2) + 1, HEADERS + [[":path", path]], true) }
    client
  end

  def eventually(message)
    limit = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 3.0
    until yield
      flunk(message) if Process.clock_gettime(Process::CLOCK_MONOTONIC) > limit
      sleep(0.01)
    end
  end

  def assert_free
    eventually("app threads stay held") { @server.pool.busy == 0 }
    assert_equal "ok", h1("/").readpartial(4096)[-2..]
  end

  def test_zero_window_responses_free_the_app_threads
    with_server
    client = zero_window(["/small"] * 3)
    eventually("no deferred response") { @server.counters.event("response.deferred") == 3 }
    assert_free
    assert_equal waiting(3), @server.response_budget.used

    3.times { |i| client.send_frame(Frame::WINDOW_UPDATE, 0, (i * 2) + 1, [1000].pack("N")) }
    ended = 0
    bytes = 0
    while ended < 3
      type = client.read_frame
      refute_equal(-1, type)
      next unless type == Frame::DATA

      bytes += client.frame_payload.bytesize
      ended += client.frame_flags & Frame::FLAG_END_STREAM
    end
    assert_equal 300, bytes
    eventually("reserved bytes remain") { @server.response_budget.used == 0 }
    lines = Array.new(4) { @log.lines.pop(timeout: 2) }
    assert_equal 3, lines.count { |line| line.include?("status=200 bytes=100 ") }
    eventually("requests stay active") { @server.counters.requests_active == 0 }
  end

  def test_deferred_http2_body_arrives_whole
    with_server
    client = zero_window([])
    client.send_headers(1, HEADERS + [[":path", "/whole"]], true)
    eventually("no deferred response") { @server.counters.event("response.deferred") == 1 }
    client.send_frame(Frame::WINDOW_UPDATE, 0, 0, [4_000_000].pack("N"))
    body = "".b
    100.times do
      client.send_frame(Frame::WINDOW_UPDATE, 0, 1, [30_000].pack("N"))
    end
    while body.bytesize < BODY.bytesize
      refute_equal(-1, client.read_frame)
      body << client.frame_payload if client.frame_type == Frame::DATA
    end
    assert_equal BODY, body
  end

  def test_last_deferred_frame_flushes_without_another_request
    with_server { |config| config.stream_output_budget = 80 }
    client = zero_window(["/small"])
    eventually("response still on app thread") { @server.response_budget.used == waiting(1) && @server.pool.busy == 0 }
    client.send_frame(Frame::WINDOW_UPDATE, 0, 1, [100].pack("N"))
    body = "".b
    Timeout.timeout(1) do
      loop do
        type = client.read_frame
        refute_equal(-1, type)
        next unless type == Frame::DATA

        body << client.frame_payload
        break if (client.frame_flags & Frame::FLAG_END_STREAM) != 0
      end
    end
    assert_equal "x" * 100, body
  rescue Timeout::Error
    flunk "received #{body.bytesize} of 100 bytes without END_STREAM"
  end

  def assert_tail_storage(tail, budget, overhead = 0)
    assert_equal BODY.byteslice(-1000, 1000), tail
    assert_equal 1000 + overhead, budget.used
    backing = ObjectSpace.reachable_objects_from(tail).grep(String).map(&:bytesize).max || 0
    assert_operator backing, :<=, budget.used, "deferred tail retains the original response"
  end

  def test_http1_deferred_tail_storage
    server = Tana::Server.new(nil)
    io = Object.new
    io.define_singleton_method(:write_nonblock) do |bytes, exception:|
      bytes.bytesize > 1000 ? bytes.bytesize - 1000 : :wait_writable
    end
    connection = Struct.new(:id, :peer_address, :tls_verified, :proxy_protocol).new(1, "127.0.0.1", false, false)
    transport = Tana::Server::HTTP1::Transport.new(connection, io, server, "".b, "".b)
    transport.send(:write_last, BODY)
    assert_tail_storage(transport.instance_variable_get(:@deferred), server.response_budget)
  ensure
    transport&.release_deferred
  end

  def test_http2_deferred_tail_storage
    server = Tana::Server.new(nil)
    session = Tana::Server::Session.new(nil, server, "127.0.0.1", 1)
    fields = Tana::Fields.new(Tana::HTTP2::HPACK::Block.new)
    transport = Tana::Server::Transport.new(session, 1, fields, 0, 0.0)
    def session.pump(transport) = nil
    def session.kick_writer = nil

    assert session.send(:defer, transport, BODY, BODY.bytesize - 1000, 0, fields)
    assert_tail_storage(transport.deferred_body, server.response_budget, OVERHEAD)
  ensure
    session.send(:undeferred, transport) if transport
  end

  def test_deferred_http2_response_times_out
    with_server { |config| config.write_timeout = 0.3 }
    client = zero_window(["/small"])
    client.handle until client.read_frame == Frame::RST_STREAM
    assert_equal Frame::CANCEL, client.frame_payload.unpack1("N")
    assert_equal 1, @server.counters.event("timeout.write")
    eventually("reserved bytes remain") { @server.response_budget.used == 0 && @server.counters.requests_active == 0 }
  end

  def test_reset_and_disconnect_release_deferred_responses
    with_server
    client = zero_window(["/small"] * 3)
    eventually("no deferred response") { @server.response_budget.used == waiting(3) }
    client.send_frame(Frame::RST_STREAM, 0, 1, [Frame::CANCEL].pack("N"))
    eventually("the reset kept its bytes") { @server.response_budget.used == waiting(2) }
    client.close
    eventually("the disconnect kept its bytes") { @server.response_budget.used == 0 && @server.counters.requests_active == 0 }
  end

  def test_drain_waits_for_a_deferred_response
    with_server
    client = zero_window(["/small"])
    eventually("no deferred response") { @server.response_budget.used == waiting(1) }
    drain = Thread.new { @server.drain }
    refute drain.join(0.8)
    client.send_frame(Frame::WINDOW_UPDATE, 0, 1, [1000].pack("N"))
    assert drain.join(3)
    client.handle until client.read_frame == Frame::DATA
    assert_equal 100, client.frame_payload.bytesize
  end

  def test_http1_response_leaves_the_app_thread_and_keeps_the_connection
    with_server { |config| config.send_buffer_size = 8192 }
    sockets = Array.new(4) { h1("/whole") }
    eventually("no deferred response") { @server.counters.event("response.deferred") == 4 }
    assert_free
    socket = sockets[0]
    head = +""
    head << socket.readpartial(1) until head.end_with?("\r\n\r\n")
    assert_equal BODY, socket.read(BODY.bytesize)
    socket.write("GET / HTTP/1.1\r\nHost: x\r\n\r\n")
    assert_equal "ok", socket.readpartial(4096)[-2..]
    sockets.each(&:close)
    eventually("reserved bytes remain") { @server.response_budget.used == 0 && @server.counters.requests_active == 0 }
  end

  def test_a_full_budget_keeps_the_app_thread
    with_server { |config| config.max_buffered_response_bytes = 0 }
    zero_window(["/small"])
    eventually("no app thread waits") { @server.pool.busy == 1 }
    sleep(0.2)
    assert_equal 1, @server.pool.busy
    assert_equal 0, @server.counters.event("response.deferred")
  end

  def test_slow_streams_give_way_to_queued_requests
    with_server do |config|
      config.send_buffer_size = 8192
      config.queue_timeout = 4.0
    end
    2.times { h1("/stream") }
    zero_window(["/stream"] * 2)
    eventually("the pool is not full") { @server.pool.busy == 4 }
    sleep(1.1)
    assert_equal 0, @server.counters.event("limit.output_wait")
    assert_equal "ok", h1("/").readpartial(4096)[-2..]
    assert_operator @server.counters.event("limit.output_wait"), :>=, 1
  end

  def test_blocked_http2_output_counts_against_the_budget
    [Tana::Server, Tana::Server::Reactor].each do |mode|
      config = Tana::Server::Config.new
      errors = Queue.new
      config.error_handler = ->(error, context) { errors << error.message if context == "app" }
      config.max_buffered_response_bytes = 1000
      config.send_buffer_size = 8192
      server = mode.new(SlowApp.new, config)
      port = server.listen_tcp("127.0.0.1", 0)
      server.start
      client = Tana::Client.tcp("127.0.0.1", port)
      client.start(100_000_000)
      client.send_headers(1, HEADERS + [[":path", "/whole"]], true)
      eventually("#{mode} kept the output") { server.counters.event("limit.output") == 1 }
      eventually("#{mode} kept reserved bytes") { server.response_budget.used == 0 }
      eventually("#{mode} kept the request active") { server.counters.requests_active == 0 }
      assert_nil errors.pop(timeout: 0), "#{mode} reported output exhaustion as an app error"
    ensure
      client&.close
      server&.stop(1.0)
    end
  end

  def test_output_waits_keeps_per_address_isolation_when_per_address_response_budget_is_disabled
    with_server do |config|
      config.max_buffered_response_bytes_per_address = 0
      config.proxy = Tana::Server::Proxy.new(Tana::Server::Proxy::X_FORWARDED_FOR, ["127.0.0.1"])
      config.send_buffer_size = 8192
      config.queue_timeout = 1.5
    end
    ["198.51.100.1", "198.51.100.2"].each do |address|
      socket = TCPSocket.new("127.0.0.1", @port)
      socket.timeout = 5
      @sockets << socket
      socket.write("GET /stream HTTP/1.1\r\nHost: x\r\nX-Forwarded-For: #{address}\r\n\r\n")
    end
    client = zero_window([])
    client.send_headers(1, HEADERS + [[":path", "/stream"], ["x-forwarded-for", "198.51.100.3"]], true)
    client.send_headers(3, HEADERS + [[":path", "/stream"], ["x-forwarded-for", "198.51.100.4"]], true)
    eventually("the pool is not full") { @server.pool.busy == 4 }
    sleep(0.2)
    queued = TCPSocket.new("127.0.0.1", @port)
    queued.timeout = 5
    @sockets << queued
    queued.write("GET / HTTP/1.1\r\nHost: x\r\nX-Forwarded-For: 198.51.100.5\r\n\r\n")
    reply = queued.readpartial(4096)
    assert_equal 0, @server.counters.event("limit.output_wait"), "distinct client addresses shed each other"
    assert_includes reply, "503"
  end

  def test_session_pending_tail_storage
    server = Tana::Server.new(nil)
    io = Object.new
    io.define_singleton_method(:write_nonblock) do |bytes, exception:|
      bytes.bytesize - 1000
    end
    session = Tana::Server::Session.new(io, server, "127.0.0.1", 1)
    session.instance_variable_set(:@http2, true)
    output = String.new(encoding: Encoding::BINARY) << BODY.byteslice(0, 1_000_000)
    session.instance_variable_get(:@engine).instance_variable_set(:@output, output)
    def session.kick_writer = nil

    session.send(:write_now)
    pending = session.instance_variable_get(:@pending)
    assert_equal 1000, pending.bytesize
    backing = ObjectSpace.reachable_objects_from(pending).grep(String).map(&:bytesize).max || 0
    assert_operator backing, :<=, pending.bytesize, "pending HTTP/2 tail retains the full output buffer"
  end

  def test_reactor_pending_tail_storage
    reactor = Tana::Server::Reactor.new(nil)
    io = Object.new
    writes = 0
    io.define_singleton_method(:write_nonblock) do |bytes, exception:|
      writes += 1
      writes == 1 ? bytes.bytesize - 1000 : :wait_writable
    end
    session = Tana::Server::Reactor::HTTP2Session.new(reactor, io, "127.0.0.1", "http", 1, "")
    output = String.new(encoding: Encoding::BINARY) << BODY.byteslice(0, 1_000_000)
    session.instance_variable_set(:@pending, output)
    observed_pending = nil
    observed_used = nil
    io.define_singleton_method(:wait_writable) do |_timeout|
      observed_pending = session.instance_variable_get(:@pending)
      observed_used = reactor.response_budget.used
      session.instance_variable_set(:@dead, true)
      nil
    end

    session.send(:write_pending, 5.0)
    assert_equal 1000, observed_pending.bytesize
    assert_equal 1000, observed_used
    backing = ObjectSpace.reachable_objects_from(observed_pending).grep(String).map(&:bytesize).max || 0
    assert_operator backing, :<=, observed_used, "pending reactor HTTP/2 tail retains the full output buffer"
    assert_equal 0, reactor.response_budget.used
  end

  def test_access_log_error_on_deferred_disconnect_cleans_up
    failing_log = Object.new
    failing_log.define_singleton_method(:log) { |_line| raise "log disk full" }
    with_server { |config| config.access_log = failing_log }
    client = zero_window(["/small"] * 2)
    eventually("no deferred response") { @server.response_budget.used == waiting(2) }
    client.close
    eventually("response budget leaked after access_log error") { @server.response_budget.used == 0 }
    eventually("active requests leaked after access_log error") { @server.counters.requests_active == 0 }
    eventually("connection leaked after access_log error") { @server.connection_count == 0 }
  end

  def test_deferred_access_log_does_not_hold_session_mutex
    entered = Queue.new
    release = Queue.new
    stream3_ready = Queue.new
    stream3_go = Queue.new
    stream3_done = Queue.new
    logged = false
    blocking_log = Object.new
    blocking_log.define_singleton_method(:log) do |line|
      if !logged && line.include?("/small")
        logged = true
        entered << true
        release.pop
      end
    end
    app = lambda do |request, response|
      case request.path
      when "/small"
        response.deliver("x" * 100)
      when "/wait"
        stream3_ready << true
        stream3_go.pop
        response.deliver("ok")
        stream3_done << true
      else
        response.deliver("ok")
      end
    end
    config = Tana::Server::Config.new
    config.error_handler = ->(_, _) {}
    config.max_threads = 4
    config.goaway_delay = 0.0
    config.access_log = blocking_log
    @server = Tana::Server.new(app, config)
    @port = @server.listen_tcp("127.0.0.1", 0)
    @server.start
    @sockets = []

    client = zero_window(["/small"])
    eventually("no deferred response") { @server.response_budget.used == waiting(1) && @server.pool.busy == 0 }
    client.send_headers(3, HEADERS + [[":path", "/wait"]], true)
    client.send_frame(Frame::WINDOW_UPDATE, 0, 3, [1000].pack("N"))
    assert stream3_ready.pop(timeout: 2)

    client.send_frame(Frame::WINDOW_UPDATE, 0, 1, [1000].pack("N"))
    assert entered.pop(timeout: 2)

    stream3_go << true
    assert stream3_done.pop(timeout: 1), "access_log on deferred stream held the session mutex"
  ensure
    release << true
  end

  def test_empty_deferred_http2_response_completes
    server = Tana::Server.new(nil)
    session = Tana::Server::Session.new(nil, server, "127.0.0.1", 1)
    engine = session.instance_variable_get(:@engine)
    engine.start(0.0)
    raw = Frame::PREFACE.dup
    Frame.write_settings(raw, 0)
    block = String.new(encoding: Encoding::BINARY)
    encoder = Tana::HTTP2::HPACK::Encoder.new
    encoder.start(block)
    HEADERS.each { |name, value| encoder.field(block, name, value) }
    encoder.field(block, ":path", "/empty")
    Frame.write_headers(raw, 1, block, true, Frame::MIN_FRAME_SIZE)
    engine.receive(raw, 0.0)
    fields = engine.stream(1).fields
    transport = Tana::Server::Transport.new(session, 1, fields, 0, 0.0)
    def session.kick_writer = nil

    assert session.send(:defer, transport, "".b, 0, 200, fields)
    assert_nil transport.deferred_body, "empty deferred response stayed queued"
    assert_empty session.instance_variable_get(:@deferred)
  ensure
    session.send(:undeferred, transport) if transport
  end

  def test_drain_output_does_not_hold_write_lock_during_access_log
    entered = Queue.new
    release = Queue.new
    stream3_ready = Queue.new
    stream3_go = Queue.new
    logged = false
    blocking_log = Object.new
    blocking_log.define_singleton_method(:log) do |line|
      if !logged && line.include?("/small")
        logged = true
        entered << true
        release.pop
      end
    end
    app = lambda do |request, response|
      case request.path
      when "/small"
        response.deliver("x" * 100)
      when "/wait"
        stream3_ready << true
        stream3_go.pop
        response.deliver("ok")
      else
        response.deliver("ok")
      end
    end
    config = Tana::Server::Config.new
    config.error_handler = ->(_, _) {}
    config.max_threads = 4
    config.goaway_delay = 0.0
    config.stream_output_budget = 40
    config.access_log = blocking_log
    @server = Tana::Server.new(app, config)
    @port = @server.listen_tcp("127.0.0.1", 0)
    @server.start
    @sockets = []

    client = zero_window(["/small"])
    eventually("no deferred response") { @server.response_budget.used == waiting(1) && @server.pool.busy == 0 }
    client.send_headers(3, HEADERS + [[":path", "/wait"]], true)
    client.send_frame(Frame::WINDOW_UPDATE, 0, 3, [1000].pack("N"))
    assert stream3_ready.pop(timeout: 2)

    client.send_frame(Frame::WINDOW_UPDATE, 0, 1, [1000].pack("N"))
    assert entered.pop(timeout: 2)

    stream3_go << true
    got_stream3 = false
    Timeout.timeout(1) do
      loop do
        type = client.read_frame
        refute_equal(-1, type)
        if client.frame_stream_id == 3 && type == Frame::DATA && client.frame_payload == "ok"
          got_stream3 = true
          break
        end
      end
    end
    assert got_stream3
  rescue Timeout::Error
    flunk "drain_output held @write_lock while running access_log for a deferred stream"
  ensure
    release << true
  end

  def test_request_trailers_after_deferred_response_do_not_cancel_stream
    config = Tana::Server::Config.new
    config.error_handler = ->(_, _) {}
    config.stream_request_bodies = true
    config.body_buffer_limit = 0
    @server = Tana::Server.new(->(_, res) { res.deliver("x" * 200_000) }, config)
    @port = @server.listen_tcp("127.0.0.1", 0)
    @server.start
    @sockets = []

    client = Tana::Client.tcp("127.0.0.1", @port, timeout: 2.0)
    @sockets << client
    client.start
    client.send_frame(Frame::SETTINGS, 0, 0, [Frame::SETTINGS_INITIAL_WINDOW_SIZE, 0].pack("nN"))
    sleep(0.05)
    post_headers = [[":method", "POST"], [":scheme", "http"], [":authority", "x"], [":path", "/up"], ["te", "trailers"]]
    client.send_headers(1, post_headers, false)
    client.send_data(1, "a", false)
    eventually("response did not defer") { @server.counters.event("response.deferred") == 1 }

    client.send_headers(1, [["x-checksum", "abc"]], true)
    client.send_frame(Frame::WINDOW_UPDATE, 0, 0, [300_000].pack("N"))
    client.send_frame(Frame::WINDOW_UPDATE, 0, 1, [300_000].pack("N"))

    received = 0
    reset_code = nil
    Timeout.timeout(2.0) do
      loop do
        ft = client.read_frame
        break if ft < 0

        if ft == Frame::RST_STREAM && client.frame_stream_id == 1
          reset_code = client.frame_payload.unpack1("N")
          break
        elsif ft == Frame::DATA && client.frame_stream_id == 1
          received += client.frame_payload.bytesize
          break if (client.frame_flags & Frame::FLAG_END_STREAM) != 0
        end
      end
    end
    assert_nil reset_code, "valid request trailers caused RST_STREAM(#{reset_code}) on deferred response"
    assert_equal 200_000, received
  end
end
