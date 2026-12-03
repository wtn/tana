require "support/connection_helper"
require "tana/client"
require "tana/server"
require "tana/server/reactor"

class TestHeaderLifetime < Minitest::Test
  include ConnectionTest

  Server = Tana::Server

  def setup
    @config = Server::Config.new
    @config.goaway_delay = 0.0
    @config.selector = :select
  end

  def connect(mode, &app)
    @server = mode.new(app, @config)
    port = @server.listen_tcp("127.0.0.1", 0)
    @server.start
    @client = Tana::Client.tcp("127.0.0.1", port, timeout: 2.0)
    @client.start
  end

  def teardown
    @client&.close
    @server&.stop(1.0)
  end

  def peer_with_budget(**options)
    @budget = Server::BodyBudget.new(@config, @config.max_buffered_header_bytes, @config.max_buffered_header_bytes_per_address)
    peer = started(**options)
    peer.connection.pending_headers = Server::PendingHeaders.new(@config, @budget, "127.0.0.1", false)
    peer
  end

  { threaded: Server, reactor: Server::Reactor }.each do |label, mode|
    define_method("test_health_check_when_header_budget_is_full_#{label}") do
      @config.health_path = "/up"
      @config.max_buffered_header_bytes = 4096
      connect(mode) do |_, response|
        response.status = 404
        response.finish
      end
      budget = @server.header_budget
      assert budget.reserve("other", 4096)
      begin
        response = @client.request("GET", "/up")
        assert_equal 200, response.status, "health check reset code #{response.reset_code}"
        assert_equal 4096, budget.used
      ensure
        budget.release("other", 4096)
      end
    end

    define_method("test_pending_upload_leaves_room_for_an_ordinary_get_#{label}") do
      @config.max_buffered_header_bytes = 2048
      connect(mode) { |_, response| response.deliver("ok") }
      @client.send_headers(1, POST, false)
      wait_until(timeout: 2) { @server.header_budget.used > 0 }
      response = @client.request("GET", "/")
      assert_equal 200, response.status, "pending upload prevented dispatch of an unrelated GET"
      assert_equal "ok", response.body
    end

    define_method("test_accepted_tunnel_leaves_room_for_an_ordinary_get_#{label}") do
      @config.max_buffered_header_bytes = 2048
      accepted = Queue.new
      connect(mode) do |request, response|
        if request.websocket?
          socket = response.accept_websocket(request)
          accepted << true
          socket.read
        else
          response.deliver("ok")
        end
      end
      headers = [
        [":method", "CONNECT"], [":scheme", "http"], [":authority", "example.com"],
        [":path", "/cable"], [":protocol", "websocket"], ["sec-websocket-version", "13"],
      ]
      @client.send_headers(1, headers, false)
      assert accepted.pop(timeout: 2), "tunnel did not open"
      response = @client.request("GET", "/")
      assert_equal 200, response.status, "accepted tunnel prevented dispatch of an unrelated GET"
      assert_equal "ok", response.body
    end
  end

  def test_trusted_proxy_clients_have_separate_header_shares
    @config.connection_header_budget = 2048
    @config.proxy = Server::Proxy.new(Server::Proxy::X_FORWARDED_FOR, ["127.0.0.1"])
    peer = peer_with_budget
    first = POST + [["x-forwarded-for", "192.0.2.1"]]
    second = POST + [["x-forwarded-for", "192.0.2.2"]]
    peer.headers(1, first, end_stream: false)
    peer.headers(3, first, end_stream: false)
    peer.headers(5, second, end_stream: false)

    assert_equal [[:headers, 1], [:refused, 3], [:headers, 5]], peer.event_names
    assert_equal [[3, Frame::REFUSED_STREAM]], peer.resets
  end

  def test_header_refusals_on_a_shared_connection_leave_other_clients_running
    @config.connection_header_budget = 2048
    @config.max_buffered_header_bytes_per_address = 0
    @config.proxy = Server::Proxy.new(Server::Proxy::X_FORWARDED_FOR, ["127.0.0.1"])
    peer = peer_with_budget(refusal_limit: 1)
    first = POST + [["x-forwarded-for", "192.0.2.1"]]
    [1, 3, 5].each { |id| peer.headers(id, first, end_stream: false) }
    assert_equal [3, 5], peer.resets.map(&:first)
    refute peer.connection.closed?
    peer.headers(7, POST + [["x-forwarded-for", "192.0.2.2"]], end_stream: false)
    assert peer.connection.stream(7)
  end

  def test_trailers_grow_the_original_reservation_until_release
    peer = peer_with_budget
    peer.headers(1, POST, end_stream: false)
    initial = @budget.used
    assert_operator initial, :>, 0
    peer.headers(1, [["x-checksum", "abc"]])
    assert_equal "abc", peer.connection.stream(1).trailers["x-checksum"]
    assert_operator @budget.used, :>, initial
    peer.connection.reset(1, Frame::CANCEL)
    assert_equal 0, @budget.used
  end

  def test_trailers_over_budget_reset_only_their_stream
    @config.connection_header_budget = 2048
    peer = peer_with_budget
    peer.headers(1, POST, end_stream: false)
    assert peer.connection.stream(1)
    peer.headers(1, [["x-note", "a" * 1024]])
    assert_equal [1], peer.resets.map(&:first)
    assert_equal 0, @budget.used
    peer.headers(3, GET)
    assert peer.connection.stream(3)
  end

  [:reset, :disconnect].each do |ending|
    define_method("test_reactor_retains_headers_until_app_returns_after_#{ending}") do
      entered = Queue.new
      release = Queue.new
      connect(Server::Reactor) do |request, response|
        if request.path == "/hold"
          entered << true
          sleep(0.005) while release.empty?
        else
          response.deliver("ok")
        end
      end
      @client.send_headers(1, GET.take(3) + [[":path", "/hold"]], true)
      assert entered.pop(timeout: 2), "app did not start"
      initial = @server.header_budget.used
      assert_operator initial, :>, 0
      if ending == :reset
        @client.send_frame(Frame::RST_STREAM, 0, 1, [Frame::CANCEL].pack("N"))
        assert_equal 200, @client.request("GET", "/").status
      else
        @client.close
        wait_until(timeout: 2) { @server.connection_count.zero? }
      end
      wait_until(timeout: 2) { @server.counters.requests_active == 1 }
      held = @server.header_budget.used
      release << true
      wait_until(timeout: 2) { @server.counters.requests_active.zero? }
      assert_equal 0, @server.header_budget.used
      assert_operator held, :>=, initial, "reservation released while the app still held the request"
    ensure
      release << true
    end
  end

  def test_open_http2_stream_headers_count_against_budget
    @config.error_handler = ->(_, _) {}
    @config.max_header_list_size = 65_536
    @config.max_buffered_header_bytes = 32_768
    @config.max_buffered_header_bytes_per_address = 32_768
    @config.body_timeout = 5.0
    connect(Server) { |_, res| res.deliver("ok") }

    big_value = "a" * 3_500
    headers = POST + Array.new(4) { |i| ["x-pad-#{i}", big_value] }
    10.times { |i| @client.send_headers((i * 2) + 1, headers, false) }
    wait_until(timeout: 2) { @server.counters.event("refused.request") == 9 }
    assert_includes 28_000..32_768, @server.header_budget.used
    @client.close
    @client = nil
    wait_until(timeout: 2) { @server.header_budget.used.zero? }
  end

  { threaded: Server, reactor: Server::Reactor }.each do |label, mode|
    define_method("test_header_reservations_#{label}") do
      @config.connection_header_budget = 3072
      @config.max_buffered_header_bytes_per_address = 4096
      @server = mode.new(->(_, res) { res.deliver("ok") }, @config)
      port = @server.listen_tcp("127.0.0.1", 0)
      @server.start
      clients = Array.new(2) do
        c = Tana::Client.tcp("127.0.0.1", port, timeout: 2.0)
        c.start
        c
      end
      begin
        headers = POST + [["x-pad", "a" * 600]]
        clients.first.send_headers(1, headers, false)
        wait_until(timeout: 2) { @server.header_budget.used > 2500 }
        clients.first.send_headers(3, headers, false)
        clients.last.send_headers(1, headers, false)
        wait_until(timeout: 2) { @server.counters.event("refused.request") == 2 }
        clients.first.send_data(1, "ok", true)
        wait_until(timeout: 2) { @server.header_budget.used.zero? }
      ensure
        clients.each(&:close)
      end
    end

    define_method("test_running_requests_count_against_the_header_budget_#{label}") do
      @config.error_handler = ->(_, _) {}
      @config.max_running_header_bytes = 65_536
      @config.max_running_header_bytes_per_address = 65_536
      release = Queue.new
      connect(mode) do |_, res|
        sleep(0.005) while release.empty?
        res.deliver("x" * 100)
      end
      @client.send_frame(Frame::SETTINGS, 0, 0, [Frame::SETTINGS_INITIAL_WINDOW_SIZE, 0].pack("nN"))
      big_value = "a" * 3_500
      headers = GET.take(3) + [[":path", "/small"]] + Array.new(4) { |i| ["x-pad-#{i}", big_value] }
      3.times { |i| @client.send_headers((i * 2) + 1, headers, true) }
      wait_until(timeout: 2) do
        @server.counters.event("refused.request") == 1 && @server.header_budget.used > 55_000
      end
      release << true
      wait_until(timeout: 2) do
        @server.header_budget.used.zero? && @server.counters.event("response.deferred") == 2
      end
      assert_equal 2, @server.counters.requests_active
      [1, 3].each { |id| @client.send_frame(Frame::WINDOW_UPDATE, 0, id, [1000].pack("N")) }
      wait_until(timeout: 2) { @server.counters.requests_active.zero? && @server.response_budget.used.zero? }
    ensure
      release << true
    end
  end

  def test_pending_headers_are_charged_while_decoding_a_batch
    @config.connection_header_budget = 4096
    peer = peer_with_budget
    headers = POST + [["x-pad", "a" * 650]]
    wire = [1, 3].map { |id| peer.frame_bytes(Frame::HEADERS, Frame::FLAG_END_HEADERS, id, peer.block(headers)) }.join
    peer.feed(wire)
    assert_includes 2600..4096, @budget.used
    assert_equal [[:headers, 1], [:refused, 3]], peer.event_names
    peer.rst_stream(1, Frame::CANCEL)
    assert_equal 0, @budget.used
    peer.headers(5, headers, end_stream: false)
    assert_equal "a" * 650, peer.connection.stream(5).fields["x-pad"]
  end

  def test_rejected_header_bytes_have_a_separate_window
    @config.connection_header_budget = 1024
    @config.max_header_list_size = 4096
    peer = peer_with_budget
    headers = POST + [["x-pad", "a" * 2100]]
    peer.headers(1, headers, end_stream: false)
    refute peer.connection.closed?
    peer.now += 10.0
    peer.headers(3, headers, end_stream: false)
    refute peer.connection.closed?
    peer.headers(5, headers, end_stream: false)
    assert peer.connection.closed?
    assert_equal "LIMIT-REFUSED-HEADERS", peer.events.last.last
    assert_equal 0, @budget.used
  end

  def test_pending_headers_refuses_reservations_after_clear
    budget = Server::BodyBudget.new(@config)
    pending = Server::PendingHeaders.new(@config, budget, "127.0.0.1", false)
    fields = fields(POST)

    assert pending.reserve(1, fields)
    assert_operator budget.used, :>, 0
    pending.clear
    assert_equal 0, budget.used
    refute pending.reserve(3, fields), "PendingHeaders#reserve succeeded after clear"
    assert_equal 0, budget.used
  end

  def test_orphaned_to_dispatch_streams_release_running_header_budget
    @config.error_handler = ->(_, _) {}
    @config.max_running_header_bytes = 65_536
    @config.max_running_header_bytes_per_address = 65_536
    @server = Server.new(->(_, res) { res.deliver("ok") }, @config)
    port = @server.listen_tcp("127.0.0.1", 0)
    @server.start

    encoder = Tana::HTTP2::HPACK::Encoder.new
    hblock = String.new(encoding: Encoding::BINARY)
    encoder.start(hblock)
    (GET + [["x-pad", "a" * 10_000]]).each { |k, v| encoder.field(hblock, k, v) }

    preface = String.new(encoding: Encoding::BINARY) << Frame::PREFACE
    batch = String.new(encoding: Encoding::BINARY)
    Frame.write_settings(batch, 0)
    Frame.write_headers(batch, 1, hblock, true, 16_384)
    10.times { Frame.write_ping(batch, false, "12345678", 0) }

    6.times do
      sock = TCPSocket.new("127.0.0.1", port)
      sock.setsockopt(Socket::IPPROTO_TCP, Socket::TCP_NODELAY, 1)
      sock.setsockopt(Socket::SOL_SOCKET, Socket::SO_LINGER, [1, 0].pack("ii"))
      sock.write(preface)
      sock.wait_readable(0.1)
      sock.write(batch)
      sock.close
      sleep(0.02)
    end

    wait_until(timeout: 2) { @server.connection_count == 0 && @server.counters.requests_active == 0 }
    assert_equal 0, @server.header_budget.running.used, "orphaned @to_dispatch streams permanently leaked header_budget.running"
    assert_equal 0, @server.header_budget.used
  end
end
