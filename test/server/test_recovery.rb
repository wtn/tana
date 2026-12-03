require "test_helper"
require "tmpdir"
require "timeout"
require "tana/server/reactor"
require "tana/server/tls"
require "tana/client"
require "support/tls_helper"

class TestRecovery < Minitest::Test
  include TanaTest
  include TLSTest
  Frame = Tana::HTTP2::Frame

  def modes(app, classes = [Tana::Server, Tana::Server::Reactor])
    classes.each do |klass|
      config = Tana::Server::Config.new
      config.max_threads = 2
      config.goaway_delay = 0.15
      config.drain_timeout = 2
      config.error_handler = ->(error, _) { @errors << error }
      @errors = Queue.new
      @server = klass.new(app, config)
      Tana::Server::HTTP1.enable(@server) if klass == Tana::Server
      Dir.mktmpdir do |dir|
        @path = File.join(dir, "http.sock")
        @server.listen_unix(@path)
        begin
          yield config
        ensure
          @server.stop(1)
        end
      end
    end
  end

  # A paused CI machine can take over a second, and so can a missed event.
  def assert_refused(socket)
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    assert socket.wait_readable(5), "the server did not refuse the connection"
    elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
    warn format("%s: refused after %.3f s", name, elapsed) if elapsed > 0.5
  end

  def h1(path = "/")
    UNIXSocket.open(@path) do |socket|
      socket.timeout = 2
      socket.write("GET #{path} HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n")
      socket.read
    end
  end

  def h2(window = 65_535)
    client = Tana::Client.unix(@path, timeout: 3)
    client.start(window)
    yield client
  ensure
    client&.close
  end

  def headers(method = "GET")
    [[":method", method], [":scheme", "http"], [":authority", "x"], [":path", "/"]]
  end

  def test_app_exceptions_leave_both_protocols_available
    failures = { "/load" => LoadError, "/missing" => NotImplementedError, "/stack" => SystemStackError }
    app = lambda do |request, response|
      raise failures[request.path] if failures.key?(request.path)
      response.deliver("ok")
    end
    modes(app) do
      @server.start
      failures.each_key { |path| assert_includes h1(path), "500 Internal Server Error" }
      assert_includes h1, "200 OK"
      h2 do |client|
        failures.each_key { |path| assert_equal 500, client.request("GET", path).status }
        assert_equal "ok", client.request("GET", "/").body
      end
      assert_equal 6, @errors.size
    end
  end

  def test_new_connection_during_drain
    modes(->(_, response) { response.deliver("ok") }) do
      @server.start
      thread = Thread.new { @server.drain }
      wait_until { @server.stopping? }
      assert_includes h1, "200 OK"
      assert thread.join(3)
    end
  end

  def test_late_request_body_and_trailers
    received = Queue.new
    app = lambda do |request, response|
      response.deliver("early")
      received << [request.body.read_all, request.trailers&.[]("x-tail")]
    end
    modes(app) do |config|
      config.body_buffer_limit = 2
      config.stream_request_bodies = true
      @server.start
      h2 do |client|
        [1, 3].each do |id|
          client.send_headers(id, headers("POST"), false)
          client.send_data(id, "one", false)
          reply = Tana::Client::Response.new
          client.send(:read_response, id, reply)
          assert_equal "early", reply.body
          client.send_data(id, "two", id == 1)
          client.send_headers(id, [["x-tail", "yes"]], true) if id == 3
          assert_equal ["onetwo", id == 3 ? "yes" : nil], received.pop(timeout: 2)
        end
      end
    end
  end

  def test_reset_stream_still_occupies_handler_slot
    started = Queue.new
    release = Queue.new
    app = ->(_, res) { started << true; release.pop(timeout: 1); res.deliver("ok") }
    modes(app, [Tana::Server::Reactor]) do |config|
      config.max_concurrent_streams = 1
      @server.start
      h2 do |client|
        client.send_headers(1, headers, true)
        assert started.pop(timeout: 1)
        client.send_frame(Frame::RST_STREAM, 0, 1, [Frame::CANCEL].pack("N"))
        client.send_headers(3, headers, true)
        reply = Tana::Client::Response.new
        client.send(:read_response, 3, reply)
        assert_equal Frame::REFUSED_STREAM, reply.reset_code
        assert_empty started
        release << true
      end
    end
  ensure
    release.close
  end

  def test_slow_reader_during_drain
    ready = Queue.new
    body = "x" * 400_000
    app = ->(_, response) { response.deliver(body); ready << true }
    modes(app, [Tana::Server]) do |config|
      config.goaway_delay = 0
      config.linger_timeout = 0.02
      config.send_buffer_size = 8192
      config.stream_output_budget = 0
      @server.start
      h2(1_000_000) do |client|
        client.send_headers(1, headers, true)
        assert ready.pop(timeout: 2)
        thread = Thread.new { @server.drain }
        sleep(0.12)
        reply = Tana::Client::Response.new
        client.send(:read_response, 1, reply)
        assert_equal body.size, reply.body.size
        assert thread.join(3)
      end
    end
  end

  def test_accept_recovers_after_descriptor_limit
    modes(->(_, res) { res.deliver("ok") }, [Tana::Server::Reactor]) do
      listener = @server.instance_variable_get(:@listeners).first.socket
      failed = false
      original = listener.method(:accept_nonblock)
      listener.define_singleton_method(:accept_nonblock) do |**opts|
        unless failed
          failed = true
          raise Errno::EMFILE
        end
        original.call(**opts)
      end
      @server.start
      assert_includes h1, "200 OK"
      assert failed
    end
  end

  def test_threaded_accept_survives_failed_socket_setup
    modes(->(_, res) { res.deliver("ok") }, [Tana::Server]) do
      listener = @server.instance_variable_get(:@listeners).first.instance_variable_get(:@socket)
      original = listener.method(:accept_nonblock)
      first = true
      listener.define_singleton_method(:accept_nonblock) do |**opts|
        socket = original.call(**opts)
        if first && socket != :wait_readable
          first = false
          socket.define_singleton_method(:setsockopt) { |*_| raise Errno::EINVAL }
        end
        socket
      end
      @server.start
      UNIXSocket.open(@path) { |s| assert s.wait_readable(1) }
      assert_includes h1, "200 OK"
    end
  end

  def test_disconnect_before_health_response
    modes(->(_, res) { res.deliver("ok") }) do |config|
      config.health_path = "/up"
      entered = Queue.new
      release = Queue.new
      @server.define_singleton_method(:healthy?) do
        entered << true
        release.pop(timeout: 1)
      end
      @server.start
      UNIXSocket.open(@path) do |socket|
        socket.write("GET /up HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n")
        assert entered.pop(timeout: 1)
      end
      release << true
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 1
      sleep(0.005) while @server.counters.connections_active > 0 && Process.clock_gettime(Process::CLOCK_MONOTONIC) < deadline
      assert_equal 1, @server.counters.event("health")
      assert_includes h1, "200 OK"
      assert_empty @errors
    end
  end

  def test_tls_admission
    pems = certificates
    modes(nil) do |config|
      config.max_handshakes_per_address = 1
      config.proxy = Tana::Server::Proxy.new(Tana::Server::Proxy::FORWARDED, ["10.0.0.1"])
      context = Tana::Server::TLS.context(pems[:chain], pems[:key])
      listen = @server.is_a?(Tana::Server) ? ->(**opts) { Tana::Server::TLS.listen(@server, "127.0.0.1", 0, context, **opts) } : ->(**opts) { @server.listen_tls("127.0.0.1", 0, context, **opts) }
      proxy = listen.call(proxy_protocol: true)
      tls = listen.call
      @server.start
      TCPSocket.open("127.0.0.1", proxy) { |s| assert_refused s }
      assert_equal 1, @server.counters.event("tls.proxy_v2_failed")
      TCPSocket.open("127.0.0.1", tls) do
        TCPSocket.open("127.0.0.1", tls) { |s| assert_refused s }
        assert_equal 1, @server.counters.event("refused.handshake")
      end
    end
  end
end
