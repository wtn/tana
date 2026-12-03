require "test_helper"
require "tana/server/reactor"
require "tana/server/http1"
require "tana/client"

class TestBodyLifecycle < Minitest::Test
  def start_server(mode, app, limit)
    config = Tana::Server::Config.new
    config.body_buffer_limit = limit
    config.drain_timeout = 0.05
    config.goaway_delay = 0.0
    config.error_handler = ->(_, _) {}
    yield config if block_given?
    @server = mode.new(app, config)
    Tana::Server::HTTP1.enable(@server) if mode == Tana::Server
    @port = @server.listen_tcp("127.0.0.1", 0)
    @server.start
  end

  def teardown
    @client&.close
    @server&.stop(0.1) unless @server&.stopping?
    @sender&.join(2)
  end

  def http2
    @client = Tana::Client.tcp("127.0.0.1", @port, timeout: 2)
    @client.start
  end

  def wait_until
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 2
    until yield
      return false if Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline

      sleep(0.005)
    end
    true
  end

  def interrupted_body(mode, protocol, limit)
    started = Queue.new
    result = Queue.new
    body = "a" * 160_000
    app = lambda do |request, response|
      first = request.body.read
      started << true
      if wait_until { response.cancelled? }
        result << (first + request.body.read_all).bytesize
      else
        result << :timeout
      end
    rescue Tana::Error => e
      result << e.rule
    end
    start_server(mode, app, limit)
    if protocol == :http1
      @client = TCPSocket.new("127.0.0.1", @port)
      @client.write("POST / HTTP/1.1\r\nHost: x\r\nContent-Length: #{body.size}\r\n\r\n#{body}")
    else
      http2
      @sender = Thread.new do
        @client.request("POST", "/", [], body)
      rescue IOError, SystemCallError
        nil
      end
    end
    assert started.pop(timeout: 2)
    protocol == :http1 ? @server.stop(0.1) : @client.close
    assert_includes [body.size, "STREAM-CANCELLED"], result.pop(timeout: 3)
    assert wait_until { @server.body_budget.used == 0 && @server.spool_budget.used == 0 }
  end

  def test_spool_write_error_releases_both_limits
    config = Tana::Server::Config.new
    config.max_spooled_body_bytes_per_address = 8
    budget = Tana::Server::SpoolBudget.new(config)
    spool = Tana::Server::BodySpool.new(budget, "client")
    spool.define_singleton_method(:open_file) { raise Errno::ENOSPC }
    assert_raises(Errno::ENOSPC) { spool.write("12345678") }
    assert_equal 0, budget.used
    assert budget.reserve("client", 8)
    budget.release("client", 8)
  end

  def start_limited_server(mode, trusted: false, per_address: 8)
    start_server(mode, ->(req, res) { res.deliver(req.body.read_all) }, 3) do |config|
      config.max_spooled_body_bytes = 16
      config.max_spooled_body_bytes_per_address = per_address
      config.proxy = Tana::Server::Proxy.new(Tana::Server::Proxy::X_FORWARDED_FOR, ["127.0.0.1"]) if trusted
    end
    http2
  end

  def hold_upload(address, budget = @server.spool_budget)
    socket = TCPSocket.new("127.0.0.1", @port)
    socket.timeout = 2
    socket.write("POST / HTTP/1.1\r\nHost: x\r\nX-Forwarded-For: #{address}\r\nContent-Length: 8\r\nConnection: close\r\n\r\nabcdef")
    assert wait_until { budget.used == 6 }
    yield socket
  ensure
    socket&.close
  end

  def upload(address, size = 4)
    @client.request("POST", "/", [["x-forwarded-for", address]], "x" * size).status
  end

  [Tana::Server, Tana::Server::Reactor].each do |mode|
    suffix = mode == Tana::Server ? "threaded" : "reactor"
    define_method("test_shared_memory_limit_#{suffix}") do
      start_server(mode, ->(req, res) { res.deliver(req.body.read_all) }, 1024) do |config|
        config.max_buffered_body_bytes_per_address = 70
        config.proxy = Tana::Server::Proxy.new(Tana::Server::Proxy::X_FORWARDED_FOR, ["127.0.0.1"])
      end
      http2
      hold_upload("2001:db8:1:2::1", @server.body_budget) do
        response = @client.request("POST", "/", [["x-forwarded-for", "2001:db8:1:2::2"]], "abc")
        assert_equal Tana::HTTP2::Frame::CANCEL, response.reset_code
        assert_equal 200, upload("2001:db8:1:3::1")
        assert_equal 6, @server.body_budget.used
      end
      assert wait_until { @server.body_budget.used == 0 }
      assert_equal 200, upload("2001:db8:1:2::1", 6)
    end

    define_method("test_http1_memory_limit_#{suffix}") do
      start_server(mode, ->(req, res) { res.deliver(req.body.read_all) }, 1024) do |config|
        config.max_buffered_body_bytes_per_address = 8
      end
      hold_upload("192.0.2.1", @server.body_budget) do |socket|
        other = TCPSocket.new("127.0.0.1", @port)
        other.timeout = 2
        other.write("POST / HTTP/1.1\r\nHost: x\r\nX-Forwarded-For: 192.0.2.2\r\nContent-Length: 3\r\nConnection: close\r\n\r\nabc")
        assert_includes other.gets, "503"
        assert_equal 6, @server.body_budget.used
        socket.write("gh")
        assert_includes socket.read, "abcdefgh"
      ensure
        other&.close
      end
      assert wait_until { @server.body_budget.used == 0 }
    end

    define_method("test_shared_spool_limit_#{suffix}") do
      start_limited_server(mode)
      hold_upload("192.0.2.1") do |socket|
        assert_equal 503, upload("192.0.2.2")
        assert_equal 6, @server.spool_budget.used
        assert_equal 1, @server.counters.event("limit.body_spool")
        socket.write("gh")
        assert_includes socket.read, "abcdefgh"
      end
      assert wait_until { @server.spool_budget.used == 0 }
      assert_equal 200, upload("192.0.2.2", 8)
    end

    define_method("test_trusted_spool_addresses_#{suffix}") do
      start_limited_server(mode, trusted: true)
      hold_upload("2001:db8:1:2::1") do
        assert_equal 503, upload("2001:0db8:0001:0002::ff")
        assert_equal 200, upload("2001:db8:1:3::1")
        assert_equal 200, upload("192.0.2.1")
      end
      assert wait_until { @server.spool_budget.used == 0 }
      assert_equal 200, upload("2001:db8:1:2::1", 8)
    end

    define_method("test_ipv4_mapped_spool_limit_#{suffix}") do
      start_limited_server(mode, trusted: true)
      hold_upload("192.0.2.1") do
        assert_equal 503, upload("::ffff:192.0.2.1")
        assert_equal 200, upload("192.0.2.2")
      end
      assert wait_until { @server.spool_budget.used == 0 }
      assert_equal 503, upload("192.0.2.1", 9)
      assert_equal 200, upload("192.0.2.1", 8)
    end

    define_method("test_spool_limit_during_append_#{suffix}") do
      start_limited_server(mode, trusted: true)
      @client.send_headers(1, [
        [":method", "POST"], [":scheme", "http"], [":authority", "x"], [":path", "/"],
        ["x-forwarded-for", "192.0.2.1"],
      ], false)
      @client.send_data(1, "abcdef", false)
      assert wait_until { @server.spool_budget.used == 6 }
      @client.send_data(1, "ghi", true)
      reply = Tana::Client::Response.new
      @client.send(:read_response, 1, reply)
      assert_equal 503, reply.status
      assert_equal 0, @server.spool_budget.used
      assert_equal 200, upload("192.0.2.1", 8)
    end

    define_method("test_malformed_proxy_address_on_spill_#{suffix}") do
      start_limited_server(mode, trusted: true)
      assert_equal 400, upload("invalid")
      assert_equal 200, upload("192.0.2.1", 8)
    end

    define_method("test_disabled_address_limit_keeps_global_limit_#{suffix}") do
      start_limited_server(mode, per_address: 0)
      hold_upload("192.0.2.1") do
        assert_equal 200, upload("192.0.2.1", 10)
        assert_equal 503, upload("192.0.2.1", 11)
      end
    end

    [:http1, :http2].each do |protocol|
      { buffer: 200_000, spool: 1024 }.each do |storage, limit|
        define_method("test_interrupted_#{protocol}_#{storage}_#{suffix}") do
          interrupted_body(mode, protocol, limit)
        end
      end
    end

    define_method("test_http1_body_timeout_#{suffix}") do
      start_server(mode, ->(req, res) { res.deliver(req.body.read_all) }, 3) do |config|
        config.body_timeout = 0.1
        config.min_body_rate = 0
      end
      ["Content-Length: 8\r\n\r\nabcd", "Transfer-Encoding: chunked\r\n\r\n2\r\nab\r\n"].each do |body|
        TCPSocket.open("127.0.0.1", @port) do |socket|
          socket.timeout = 2
          socket.write("POST / HTTP/1.1\r\nHost: x\r\n#{body}")
          assert_includes socket.gets, "408"
          assert wait_until { @server.body_budget.used == 0 && @server.spool_budget.used == 0 }
        end
      end
      assert_equal 2, @server.counters.event("timeout.body")
    end

    define_method("test_body_deadline_precedes_rate_window_#{suffix}") do
      start_server(mode, ->(req, res) { res.deliver(req.body.read_all) }, 3) do |config|
        config.body_timeout = 0.15
        config.body_rate_period = 10.0
      end
      TCPSocket.open("127.0.0.1", @port) do |socket|
        socket.timeout = 2
        socket.write("POST / HTTP/1.1\r\nHost: x\r\nContent-Length: 20000\r\n\r\n#{"a" * 12000}")
        assert_includes socket.gets, "408"
      end
      assert wait_until { @server.spool_budget.used == 0 }
    end

    define_method("test_http2_body_timeout_#{suffix}") do
      start_server(mode, ->(req, res) { res.deliver(req.body.read_all) }, 3) do |config|
        config.body_timeout = 0.1
        config.min_body_rate = 0
      end
      http2
      @client.send_headers(1, [[":method", "POST"], [":scheme", "http"], [":authority", "x"], [":path", "/"]], false)
      @client.send_data(1, "abcd", false)
      reply = Tana::Client::Response.new
      @client.send(:read_response, 1, reply)
      assert_equal 408, reply.status
      assert_equal 1, @server.counters.event("timeout.body")
      assert_equal 0, @server.spool_budget.used
      assert_equal "next", @client.request("POST", "/", [], "next").body
    end
  end
end
