require "support/server_helper"
require "timeout"
require "tana/server/reactor"
require "tana/server/http1"

# What one client can hold, and what is left for the others.
class TestSharedBudgets < Minitest::Test
  include TanaTest

  Frame = Tana::HTTP2::Frame
  MODES = { threaded: Tana::Server, reactor: Tana::Server::Reactor }.freeze
  HEAD = [[":method", "GET"], [":scheme", "http"], [":authority", "x"]].freeze
  UPLOAD = [[":method", "POST"], [":scheme", "http"], [":authority", "x"], [":path", "/upload"]].freeze

  def setup
    @sockets = []
    @servers = []
  end

  def teardown
    @sockets.each(&:close)
    @servers.each { |server| server.stop(1.0) }
  end

  def serve(mode, app)
    config = Tana::Server::Config.new
    config.error_handler = ->(_, _) {}
    config.goaway_delay = 0.0
    config.proxy = Tana::Server::Proxy.new(Tana::Server::Proxy::X_FORWARDED_FOR, ["127.0.0.1"])
    yield config if block_given?
    @server = mode.new(app, config)
    Tana::Server::HTTP1.enable(@server) if mode == Tana::Server
    @port = @server.listen_tcp("127.0.0.1", 0)
    @server.start
    @servers << @server
  end

  def client(window: nil, timeout: 3.0)
    client = Tana::Client.tcp("127.0.0.1", @port, timeout: timeout)
    @sockets << client
    client.start
    client.send_frame(Frame::SETTINGS, 0, 0, [Frame::SETTINGS_INITIAL_WINDOW_SIZE, window].pack("nN")) if window
    client
  end

  def from(address) = ["x-forwarded-for", address]

  def eventually(message)
    limit = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 3.0
    until yield
      flunk(message) if Process.clock_gettime(Process::CLOCK_MONOTONIC) > limit
      sleep(0.01)
    end
  end

  def event(name) = @server.counters.event(name)

  MODES.each do |label, mode|
    define_method("test_responses_that_wait_hold_no_header_budget_#{label}") do
      serve(mode, ->(_, response) { response.deliver("x" * 100) })
      slow = client(window: 0)
      5.times { |i| slow.send_headers((i * 2) + 1, HEAD + [[":path", "/"], ["x-pad", "p" * 3000]], true) }
      eventually("no deferred responses") { event("response.deferred") == 5 }
      eventually("the headers stayed charged") { @server.header_budget.used == 0 }
      assert_operator @server.response_budget.used, :>, 500
      5.times { |i| slow.send_frame(Frame::WINDOW_UPDATE, 0, (i * 2) + 1, [100].pack("N")) }
      eventually("the responses did not end") { @server.response_budget.used == 0 && @server.counters.requests_active == 0 }
    end

    define_method("test_the_access_log_of_a_deferred_response_#{label}") do
      lines = Queue.new
      log = Object.new
      log.define_singleton_method(:log) { |line| lines << line }
      serve(mode, ->(_, response) { response.deliver("x" * 100) }) { |config| config.access_log = log }
      slow = client(window: 0)
      slow.send_headers(1, HEAD + [[":path", "/page?q=1"], from("203.0.113.7")], true)
      eventually("no deferred response") { event("response.deferred") == 1 }
      assert_empty lines
      slow.send_frame(Frame::WINDOW_UPDATE, 0, 1, [100].pack("N"))
      line = lines.pop(timeout: 2)
      assert_includes line, "address=203.0.113.7 GET /page status=200 bytes=100 "
    end

    define_method("test_an_answered_upload_does_not_stop_the_connection_#{label}") do
      app = lambda do |request, response|
        response.status = 401 if request.request_method == "POST"
        response.deliver("x" * 10)
      end
      serve(mode, app) do |config|
        config.stream_request_bodies = true
        config.body_buffer_limit = 1000
      end
      one = client(window: 0)
      chunk = "u" * 16_384
      one.send_headers(1, UPLOAD, false)
      one.send_data(1, chunk, false)
      eventually("no deferred response") { event("response.deferred") == 1 }
      # More than the connection window of 4 MiB in all.
      sent = chunk.bytesize
      window = 65_535 - sent
      while sent < 6_000_000
        while window < chunk.bytesize
          refute_equal(-1, one.read_frame)
          window += one.frame_payload.unpack1("N") if one.frame_type == Frame::WINDOW_UPDATE && one.frame_stream_id == 0
          one.handle
        end
        one.send_data(1, chunk, false)
        sent += chunk.bytesize
        window -= chunk.bytesize
      end
      eventually("the answered upload was buffered") { @server.body_budget.used == 0 }
    end

    define_method("test_parked_uploads_leave_the_connection_window_open_#{label}") do
      serve(mode, ->(request, response) { response.deliver(request.body.read_all.bytesize.to_s) }) do |config|
        config.connection_window_size = 65_536
        config.initial_window_size = 65_536
        config.body_buffer_limit = 65_536
      end
      one = client
      credit = Frame::DEFAULT_WINDOW_SIZE
      3.times do |i|
        one.send_headers((i * 2) + 1, UPLOAD, false)
        3.times { one.send_data((i * 2) + 1, "u" * 15_000, false) }
        credit -= 45_000
        # The first connection update can add just one byte.
        while credit < 45_000
          type = one.read_frame
          refute_equal(-1, type)
          if type == Frame::WINDOW_UPDATE && one.frame_stream_id == 0
            credit += Frame.uint31(one.frame_payload, 0)
          else
            one.handle
          end
        end
      end
      assert_equal "20000", one.request("POST", "/upload", nil, "v" * 20_000).body
    end

    define_method("test_a_full_response_budget_takes_from_the_largest_holder_#{label}") do
      serve(mode, ->(request, response) { response.deliver("x" * request.path[1..].to_i) }) do |config|
        config.max_buffered_response_bytes = 1_000_000
        config.max_buffered_response_bytes_per_address = 600_000
        config.write_timeout = 20.0
      end
      holders = ["198.51.100.1", "198.51.100.2"].map do |address|
        holder = client(window: 0)
        4.times { |i| holder.send_headers((i * 2) + 1, HEAD + [[":path", "/120000"], from(address)], true) }
        holder
      end
      eventually("the holders did not fill the budget") { @server.response_budget.used > 950_000 }
      other = client(window: 0)
      other.send_headers(1, HEAD + [[":path", "/100000"], from("203.0.113.7")], true)
      eventually("no response gave way") { event("limit.output") >= 1 && @server.response_budget.used <= 1_000_000 }
      other.send_frame(Frame::WINDOW_UPDATE, 0, 1, [100_000].pack("N"))
      received = 0
      while received < 65_000
        refute_equal(-1, other.read_frame)
        refute_equal Frame::RST_STREAM, other.frame_type, "the small holder lost its response"
        received += other.frame_payload.bytesize if other.frame_type == Frame::DATA
      end
      assert_equal 2, holders.size
    end
  end

  def test_the_reactor_limits_running_requests
    release = Queue.new
    app = lambda do |request, response|
      sleep(0.005) while request.path == "/hold" && release.empty?
      response.deliver("ok")
    end
    serve(Tana::Server::Reactor, app) do |config|
      config.max_active_requests = 4
      config.max_active_requests_per_address = 2
    end
    one = client
    3.times { |i| one.send_headers((i * 2) + 1, HEAD + [[":path", "/hold"], from("198.51.100.1")], true) }
    one.handle until one.read_frame == Frame::RST_STREAM
    assert_equal [5, Frame::REFUSED_STREAM], [one.frame_stream_id, one.frame_payload.unpack1("N")]
    assert_equal 1, event("refused.active")
    assert_equal 200, one.request("GET", "/", [from("198.51.100.2")]).status
    release << true
    eventually("the slots stayed taken") { @server.counters.requests_active == 0 }
    assert_equal 200, one.request("GET", "/", [from("198.51.100.1")]).status
  end

  def test_the_reactor_charges_streamed_bytes_that_wait
    serve(Tana::Server::Reactor, ->(_, response) { response.write("x" * 50_000) })
    slow = client(window: 0)
    slow.send_headers(1, HEAD + [[":path", "/"]], true)
    eventually("the waiting write is not charged") { @server.response_budget.used == 50_000 }
    slow.send_frame(Frame::RST_STREAM, 0, 1, [Frame::CANCEL].pack("N"))
    eventually("the charge stayed") { @server.response_budget.used == 0 && @server.counters.requests_active == 0 }
  end

  def test_blocked_output_counts_the_queue_behind_it
    MODES.each_value do |mode|
      serve(mode, ->(_, response) { response.deliver("x" * 200_000) }) { |config| config.send_buffer_size = 8192 }
      slow = Tana::Client.tcp("127.0.0.1", @port)
      @sockets << slow
      slow.start(100_000_000)
      8.times { |i| slow.send_headers((i * 2) + 1, HEAD + [[":path", "/"]], true) }
      eventually("#{mode} did not charge the queued output") { @server.response_budget.used > 600_000 }
      slow.close
      eventually("#{mode} kept the charge") { @server.response_budget.used == 0 }
    end
  end

  def budget(limit, per_address)
    config = Tana::Server::Config.new
    config.max_buffered_response_bytes = limit
    config.max_buffered_response_bytes_per_address = per_address
    Tana::Server::ResponseBudget.new(config)
  end

  def test_response_budget_debts
    budget = budget(1000, 600)
    assert budget.reserve("a", 600)
    refute budget.reserve("a", 1), "above the share of the address"
    assert budget.reserve("b", 400)
    refute budget.shed?("a", 100)
    assert budget.reserve("c", 100), "a small holder found no room"
    refute budget.shed?("b", 100)
    assert budget.shed?("a", 60)
    assert budget.shed?("a", 60)
    refute budget.shed?("a", 60), "more was taken back than the other client needed"
    refute budget.reserve("d", 301), "a large request took from a holder of similar size"
    assert budget.reserve("d", 150)
    refute budget.reserve("e", 1), "the overdraft has a limit"
    { "a" => 600, "b" => 400, "c" => 100, "d" => 150 }.each { |key, bytes| budget.release(key, bytes) }
    assert_equal 0, budget.used
    assert budget.reserve("a", 600)
    refute budget.shed?("a", 100), "a debt outlived the shortage"
  end

  def test_body_timeout_408_counts_as_refusal
    serve(Tana::Server, ->(_, res) { res.deliver("ok") }) do |config|
      config.body_timeout = 0.05
      config.max_concurrent_streams = 101
      config.proxy = nil
    end
    one = client(timeout: 2.0)
    101.times { |i| one.send_headers((i * 2) + 1, UPLOAD, false) }
    eventually("101 body-timeout 408s never tripped record_refusal to close the connection") do
      event("timeout.body") >= 101 && @server.connection_count == 0
    end
  end

  def test_reactor_http1_response_counts_against_response_budget
    started = Queue.new
    body = "x" * 2_000_000
    app = lambda do |_req, res|
      started << true
      res.deliver(body)
    end
    serve(Tana::Server::Reactor, app) do |config|
      config.max_buffered_response_bytes = 1000
      config.send_buffer_size = 8192
    end
    socket = TCPSocket.new("127.0.0.1", @port)
    @sockets << socket
    socket.write("GET / HTTP/1.1\r\nHost: x\r\n\r\n")
    assert started.pop(timeout: 2), "reactor did not dispatch request"
    eventually("reactor HTTP/1 held 2 MB response with no response_budget enforcement") do
      event("limit.output") >= 1 || @server.response_budget.used > 0 || @server.counters.requests_active == 0
    end
  end

  def test_address_shares_follow_configured_limits_until_overridden
    config = Tana::Server::Config.new
    config.max_connections = 20
    config.max_tunnels = 10
    assert_equal 10, config.max_connections_per_address
    assert_equal 5, config.max_tunnels_per_address
    config.max_connections_per_address = 0
    config.max_tunnels_per_address = 2
    config.max_connections = 40
    config.max_tunnels = 20
    assert_equal 0, config.max_connections_per_address
    assert_equal 2, config.max_tunnels_per_address
  end

  def test_tunnels_have_per_address_share
    hold = Queue.new
    ready = Queue.new
    app = lambda do |request, response|
      ws = response.accept_websocket(request)
      ready << true
      hold.pop
      ws.close
    end
    serve(Tana::Server, app) do |config|
      config.max_tunnels = 4
      config.max_tunnels_per_address = 3
    end
    client_a = client(timeout: 2.0)
    4.times do |i|
      client_a.send_headers(
        (i * 2) + 1,
        [[":method", "CONNECT"], [":protocol", "websocket"], [":scheme", "http"], [":authority", "x"],
         [":path", "/ws"], ["sec-websocket-version", "13"], from("198.51.100.1")],
        false,
      )
    end
    3.times { assert ready.pop(timeout: 2), "tunnel did not open" }
    eventually("fourth tunnel was not refused") { event("refused.tunnel") == 1 }

    client_b = client(timeout: 2.0)
    client_b.send_headers(
      1,
      [[":method", "CONNECT"], [":protocol", "websocket"], [":scheme", "http"], [":authority", "x"],
       [":path", "/ws"], ["sec-websocket-version", "13"], from("198.51.100.2")],
      false,
    )
    frame_type = client_b.read_frame
    frame_type = client_b.read_frame until frame_type == Frame::HEADERS || frame_type == -1
    block = Tana::HTTP2::HPACK::Block.new
    Tana::HTTP2::HPACK::Decoder.new.decode(client_b.frame_payload, 0, client_b.frame_payload.bytesize, block)
    status = Tana::Fields.new(block)[":status"]
    assert_equal "200", status
  ensure
    5.times { hold << true }
  end

  def test_connections_have_per_address_share
    config = Tana::Server::Config.new
    config.error_handler = ->(_, _) {}
    config.goaway_delay = 0.0
    config.max_connections = 4
    config.max_connections_per_address = 3
    @server = Tana::Server::Reactor.new(->(_, res) { res.deliver("ok") }, config)
    port = @server.listen_tcp("127.0.0.1", 0)
    other_port = @server.listen_tcp("::1", 0)
    @server.start
    @servers << @server

    3.times do
      sock = TCPSocket.new("127.0.0.1", port)
      @sockets << sock
      sock.timeout = 2.0
      sock.write("GET / HTTP/1.1\r\nHost: x\r\n\r\n")
      assert_includes sock.readpartial(4096), "200 OK"
    end
    @sockets << TCPSocket.new("127.0.0.1", port)
    eventually("fourth connection admitted") { event("refused.connection") == 1 }

    other = TCPSocket.new("::1", other_port)
    @sockets << other
    other.write("GET / HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n")
    reply = other.wait_readable(1.0) ? other.read : ""
    assert_includes reply, "200 OK"
  end

  MODES.each do |label, mode|
    define_method("test_early_rejected_uploads_keep_shared_connection_open_#{label}") do
      entered = Queue.new
      release = Queue.new
      app = lambda do |request, response|
        if request.path == "/slow"
          entered << true
          release.pop
          response.deliver("slow-ok")
        else
          response.status = 401
          response.deliver("denied")
        end
      end
      serve(mode, app) do |config|
        config.stream_request_bodies = true
        config.initial_window_size = 1_048_576
        config.connection_window_size = 2_097_152
        config.proxy = nil
      end

      one = client(timeout: 5.0)
      one.send_headers(1, HEAD + [[":path", "/slow"]], true)
      assert entered.pop(timeout: 2), "slow stream did not start"

      chunk = "b".b * 16_384
      [3, 5].each do |id|
        one.send_headers(id, UPLOAD, false)
        60.times { |i| one.send_data(id, chunk, i == 59) }
      end
      sleep(0.1)
      release << true

      body = "".b
      got_goaway = false
      Timeout.timeout(3) do
        loop do
          type = one.read_frame
          break if type < 0

          if type == Frame::GOAWAY
            got_goaway = true
            break
          end
          one.handle
          if one.frame_stream_id == 1 && type == Frame::DATA
            body << one.frame_payload
            break if (one.frame_flags & Frame::FLAG_END_STREAM) != 0
          end
        end
      end
      refute got_goaway, "two early-rejected uploads triggered GOAWAY on shared connection"
      assert_equal "slow-ok", body
    ensure
      release << true
    end
  end

  def test_unix_listener_does_not_halve_max_tunnels_or_max_active_requests
    config = Tana::Server::Config.new
    config.max_tunnels = 4
    config.max_active_requests = 4
    empty_fields = Tana::Fields.new(Tana::HTTP2::HPACK::Block.new)

    server = Tana::Server.new(->(_, res) { res.deliver("ok") }, config)
    key = server.body_budget.address(nil, empty_fields, false, false)
    assert_equal [true, true, true, true], Array.new(4) { server.tunnel_started(key) }, "UNIX listener halved max_tunnels via '' key"

    reactor = Tana::Server::Reactor.new(->(_, res) { res.deliver("ok") }, config)
    rkey = reactor.body_budget.address(nil, empty_fields, false, false)
    assert_equal [true, true, true, true], Array.new(4) { reactor.request_admitted(rkey) }, "UNIX listener halved max_active_requests via '' key"
  end
end
