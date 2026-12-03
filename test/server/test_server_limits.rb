require "support/server_helper"
require "stringio"
require "tana/server/access_log"

# Build step 5: the queue in front of the pool, the health path, the
# named timeouts, drain, counters and the access log.
class TestServerLimits < Minitest::Test
  include ServerTest

  def hold(one, id)
    one.send_headers(id, [[":method", "GET"], [":scheme", "http"], [":authority", "localhost"], [":path", "/hold"]], true)
    @app.seen.pop
  end

  def read_until(one, type)
    seen = []
    while (got = one.read_frame) >= 0
      one.handle
      seen << got
      break if got == type
    end
    seen
  end

  def test_a_request_waits_in_the_queue_for_an_app_thread
    start_server { |config| config.max_threads = 1 }
    one = client
    hold(one, 1)
    waiter = Thread.new { client.request("GET", "/") }
    sleep 0.05
    assert_equal 1, @server.pool.queued
    @app.release

    assert_equal "hello", waiter.value.body
    assert_equal 0, @server.counters.event("refused.pool")
  end

  def test_a_request_is_refused_after_the_queue_timeout
    start_server do |config|
      config.max_threads = 1
      config.queue_timeout = 0.05
    end
    one = client
    hold(one, 1)
    response = client.request("GET", "/")

    assert_equal Frame::REFUSED_STREAM, response.reset_code
    assert_equal 1, @server.counters.event("refused.pool")
    @app.release
    assert_equal "hello", client.request("GET", "/").body
    assert_equal 1, @server.stats["pool_expired_total"]
  end

  def test_full_pool_recovers_after_release
    start_server do |config|
      config.max_threads = 1
      config.max_queue = 0
    end
    hold(client, 1)
    assert_equal Frame::REFUSED_STREAM, client.request("GET", "/").reset_code
    assert_equal 1, @server.stats["pool_rejected_total"]
    @app.release
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 2
    sleep 0.01 while @server.stats["pool_busy"] == 1 && Process.clock_gettime(Process::CLOCK_MONOTONIC) < deadline
    assert_equal "hello", client.request("GET", "/").body
  end

  def test_the_health_path_is_answered_while_the_pool_is_busy
    start_server do |config|
      config.max_threads = 1
      config.max_queue = 0
      config.health_path = "/up"
    end
    one = client
    hold(one, 1)
    response = one.request("GET", "/up")

    assert_equal [200, "ok\n", "3"], [response.status, response.body, response.fields["content-length"]]
    assert_equal [200, ""], one.request("HEAD", "/up").then { |head| [head.status, head.body] }
    assert_equal Frame::REFUSED_STREAM, one.request("POST", "/up", [], "x").reset_code
    @app.release
  end

  def test_the_health_path_is_503_while_a_request_is_stuck
    start_server do |config|
      config.health_path = "/up"
      config.stuck_after = 0.05
    end
    one = client
    assert_equal 200, one.request("GET", "/up").status
    hold(one, 3)
    sleep 0.08
    response = one.request("GET", "/up")

    assert_equal [503, "unavailable\n"], [response.status, response.body]
    @app.release
    sleep 0.02
    assert_equal 200, one.request("GET", "/up").status
  end

  # RFC 9113 6.8
  def test_drain_in_two_steps
    start_server do |config|
      config.health_path = "/up"
      config.goaway_delay = 0.3
      config.drain_timeout = 5.0
    end
    one = client
    hold(one, 1)
    drainer = Thread.new { @server.drain }
    read_until(one, Frame::GOAWAY)
    assert_equal [0x7fffffff, Frame::NO_ERROR], [one.goaway_last_stream_id, one.goaway_code]

    assert_equal 503, one.request("GET", "/up").status
    assert_equal "hello", one.request("GET", "/").body
    read_until(one, Frame::GOAWAY)
    assert_equal 5, one.goaway_last_stream_id
    @app.release
    frames = read_until(one, -1)
    drainer.join(5)

    assert_includes frames, Frame::HEADERS
    assert_equal 0, @server.connection_count
    @server = nil
  end

  def test_drain_closes_after_the_drain_timeout
    start_server do |config|
      config.goaway_delay = 0.0
      config.drain_timeout = 0.2
    end
    one = client
    hold(one, 1)
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    @server.drain
    elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started

    assert_operator elapsed, :<, 2.0
    read_until(one, -1)
    assert_equal(-1, one.read_frame)
    assert_equal 0, @server.connection_count
    @app.release
    @server = nil
  end

  # A client that sends nothing gets no HTTP/2 frame: the server
  # writes after the first bytes of the client.
  def test_preface_timeout_of_a_silent_client
    start_server { |config| config.preface_timeout = 0.1 }
    socket = UNIXSocket.new(@path)
    socket.timeout = 5

    assert_equal "", socket.read
    assert_equal 1, @server.counters.event("timeout.preface")
  ensure
    socket&.close
  end

  # A client that sends the start of the preface and stops.
  def test_preface_timeout
    start_server { |config| config.preface_timeout = 0.1 }
    socket = UNIXSocket.new(@path)
    socket.timeout = 5
    socket.write("PRI * HTTP/2.0\r\n")
    bytes = socket.read

    refute_empty bytes
    position = 0
    types = []
    while (size = Frame.size(bytes, position, 16_384)) > 0
      types << Frame.type(bytes, position)
      position += size
    end
    assert_equal Frame::GOAWAY, types.last
    assert_equal 1, @server.counters.event("timeout.preface")
    socket.close
  end

  def test_idle_timeout
    start_server { |config| config.idle_timeout = 0.15 }
    one = client
    assert_equal "hello", one.request("GET", "/").body
    read_until(one, -1)

    assert_equal [1, Frame::NO_ERROR], [one.goaway_last_stream_id, one.goaway_code]
    assert_equal 1, @server.counters.event("timeout.idle")
  end

  def test_an_open_request_keeps_an_idle_connection
    start_server do |config|
      config.idle_timeout = 0.1
      config.ping_interval = 30.0
    end
    one = client
    hold(one, 1)
    sleep 0.3
    @app.release

    assert_includes read_until(one, Frame::HEADERS), Frame::HEADERS
    assert_equal 0, @server.counters.event("timeout.idle")
  end

  def test_ping_keeps_a_connection_whose_peer_answers
    start_server do |config|
      config.ping_interval = 0.1
      config.ping_timeout = 0.2
    end
    one = client
    hold(one, 1)
    seen = read_until(one, Frame::PING)
    assert_includes seen, Frame::PING
    assert_equal "tanaping", one.frame_payload
    3.times { read_until(one, Frame::PING) }
    @app.release

    assert_includes read_until(one, Frame::HEADERS), Frame::HEADERS
    assert_equal 0, @server.counters.event("timeout.ping")
  end

  def test_ping_timeout_ends_a_connection_whose_peer_is_silent
    start_server do |config|
      config.ping_interval = 0.1
      config.ping_timeout = 0.1
      config.linger_timeout = 0.05
    end
    one = client
    hold(one, 1)
    sleep 0.5

    assert_equal 1, @server.counters.event("timeout.ping")
    assert_equal 0, @server.connection_count
    @app.release
  end

  def test_a_slow_request_body_gets_a_408_before_the_app_runs
    start_server do |config|
      config.min_body_rate = 1000
      config.body_rate_period = 0.1
    end
    one = client
    one.send_headers(1, [[":method", "POST"], [":scheme", "http"], [":authority", "localhost"], [":path", "/echo"]], false)
    one.send_data(1, "slow", false)
    # The head is decoded, so the HPACK table of the client follows
    # the date field of the 408.
    response = Tana::Client::Response.new
    one.send(:read_response, 1, response)

    assert_equal 408, response.status
    assert_match(/ GMT\z/, response.fields["date"])
    assert_equal Frame::RST_STREAM, one.read_frame
    assert_equal Frame::NO_ERROR, Frame.uint32(one.frame_payload, 0)
    assert_equal 1, @server.counters.event("timeout.body")
    assert_equal "hello", one.request("GET", "/").body
  end

  def test_a_slow_request_body_cancels_the_app_after_dispatch
    start_server do |config|
      config.body_buffer_limit = 10
      config.stream_request_bodies = true
      config.min_body_rate = 1000
      config.body_rate_period = 0.1
    end
    one = client
    one.send_headers(1, [[":method", "POST"], [":scheme", "http"], [":authority", "localhost"], [":path", "/count"]], false)
    one.send_data(1, "x" * 50, false)
    read_until(one, Frame::RST_STREAM)

    assert_equal Frame::CANCEL, Frame.uint32(one.frame_payload, 0)
    assert_equal 1, @server.counters.event("timeout.body")
    assert_empty @errors
  end

  def test_a_body_at_the_minimum_rate_passes
    start_server do |config|
      config.min_body_rate = 1000
      config.body_rate_period = 0.1
    end
    one = client
    one.send_headers(1, [[":method", "POST"], [":scheme", "http"], [":authority", "localhost"], [":path", "/echo"]], false)
    4.times do
      one.send_data(1, "x" * 200, false)
      sleep 0.06
    end
    one.send_data(1, "", true)

    assert_includes read_until(one, Frame::DATA), Frame::HEADERS
    assert_equal 0, @server.counters.event("timeout.body")
  end

  def test_counters_and_the_process_title
    start_server
    one = client
    3.times { one.request("GET", "/") }
    one.request("GET", "/", [["connection", "close"]])
    hold(one, 9)
    counters = @server.counters

    assert_equal [1, 1], [counters.connections_active, counters.connections_total]
    assert_equal [1, 4], [counters.requests_active, counters.requests_total]
    assert_equal 1, counters.event("refused.request")
    assert_equal "tana: connections 1/1 requests 1/4", counters.title
    @app.release
    one.close
    sleep 0.05
    assert_equal [0, 1, 0], [counters.connections_active, counters.connections_total, counters.requests_active]
  end

  def test_access_log
    io = StringIO.new
    log = Tana::Server::AccessLog.new(io)
    start_server do |config|
      config.access_log = log
      config.proxy = Tana::Server::Proxy.new(Tana::Server::Proxy::FORWARDED, [], unix: true)
    end
    one = client
    one.request("POST", "/echo?a=1", [["forwarded", "for=203.0.113.9"]], "hello")
    one.request("GET", "/raise-late")
    sleep 0.05
    log.close
    lines = io.string.lines

    assert_match(/\Aconnection=1 stream=1 address=203\.0\.113\.9 POST \/echo status=200 bytes=5 queue=\S+ seconds=\S+ reset=-1\n\z/, lines[0])
    assert_match(/\Aconnection=1 stream=3 address=- GET \/raise-late status=200 bytes=7 queue=\S+ seconds=\S+ reset=2\n\z/, lines[1])
    assert_equal 2, lines.length
    @errors.pop
  end

  class BlockingLogIO
    attr_reader :lines

    def initialize
      @lines = []
      @entered = Thread::Queue.new
      @release = Thread::Queue.new
      @blocked = false
    end

    def write(line)
      if !@blocked
        @blocked = true
        @entered << true
        @release.pop
      end
      @lines << line
      line.bytesize
    end

    def flush
      nil
    end

    def wait_until_blocked
      @entered.pop
    end

    def unblock
      @release << true
    end
  end

  def test_access_log_drops_lines_when_queue_is_full
    io = BlockingLogIO.new
    log = Tana::Server::AccessLog.new(io, max_queue: 2)
    assert log.log("first\n")
    io.wait_until_blocked
    assert log.log("second\n")
    assert log.log("third\n")
    refute log.log("fourth\n")
    refute log.log("fifth\n")
    assert_equal 2, log.dropped

    io.unblock
    log.close
    refute log.log("after\n")
    assert_equal ["first\n", "second\n", "third\n"], io.lines
    assert_equal 2, log.dropped
  end

  def test_max_connections_refuses_excess_connections
    start_server { |config| config.max_connections = 2 }
    c1 = client
    c2 = client
    assert_equal "hello", c1.request("GET", "/").body
    assert_equal "hello", c2.request("GET", "/").body

    extra = UNIXSocket.new(@path)
    extra.timeout = 2
    assert_equal "", extra.read
    extra.close

    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 2.0
    sleep(0.01) until @server.counters.event("refused.connection") == 1 || Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
    assert_equal 1, @server.counters.event("refused.connection")
    assert_equal 2, @server.connection_count

    c1.close
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 2.0
    sleep(0.01) until @server.connection_count == 1 || Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
    c3 = client
    assert_equal "hello", c3.request("GET", "/").body
  end

  def test_reader_start_failure_returns_the_connection_slot
    start_server { |config| config.max_connections = 1 }
    pool = @server.pool
    pool.define_singleton_method(:start_reader) do |_reader|
      singleton_class.remove_method(:start_reader)
      raise ThreadError, "no threads"
    end
    socket = UNIXSocket.new(@path)
    socket.timeout = 2
    assert_nil socket.read(1)
    assert_equal "hello", client.request("GET", "/").body
  ensure
    socket&.close
  end

  def test_requests_above_the_share_of_a_connection_wait_for_a_thread
    start_server do |config|
      config.max_threads = 2
      config.max_queue = 2
    end
    one = client
    hold(one, 1)
    get = [[":method", "GET"], [":scheme", "http"], [":authority", "localhost"], [":path", "/"]]
    [3, 5, 7].each { |id| one.send_headers(id, get, true) }
    # The queue has room for two, and a reset request leaves it.
    assert_includes read_until(one, Frame::RST_STREAM), Frame::RST_STREAM
    assert_equal [7, Frame::REFUSED_STREAM], [one.frame_stream_id, one.frame_payload.unpack1("N")]
    one.send_frame(Frame::RST_STREAM, 0, 3, [Frame::CANCEL].pack("N"))
    # The PING acknowledgement comes after the server has read the reset.
    one.send_frame(Frame::PING, 0, 0, "x" * 8)
    assert_includes read_until(one, Frame::PING), Frame::PING
    @app.release
    answered = []
    while answered.length < 2
      type = one.read_frame
      refute_equal(-1, type)
      one.handle
      answered << one.frame_stream_id if type == Frame::HEADERS
    end
    assert_equal [1, 5], answered
    assert_equal 1, @server.counters.event("refused.pool")
  end

  def test_one_connection_leaves_a_worker_free
    start_server do |config|
      config.max_threads = 2
      config.queue_timeout = 0.2
    end
    one = client
    hold(one, 1)
    one.send_headers(3, [[":method", "GET"], [":scheme", "http"], [":authority", "localhost"], [":path", "/"]], true)
    assert_includes read_until(one, Frame::RST_STREAM), Frame::RST_STREAM
    assert_equal "hello", client.request("GET", "/").body
  ensure
    @app.release
  end
end
