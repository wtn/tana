require "test_helper"
require "rackup/handler"
require "socket"
require "tmpdir"
require "tana/client"

class TestRackupHandler < Minitest::Test
  include TanaTest

  def test_handler_lookup_and_options
    handler = Rackup::Handler.get("tana")

    assert_equal Rackup::Handler::Tana, handler
    assert_equal Rackup::Handler::Tana, Rackup::Handler.get(:Tana)
    options = handler.valid_options
    assert_includes options.keys, "Host=HOST"
    assert_includes options.keys, "Port=PORT"
    assert_includes options.keys, "Threads=COUNT"
    assert_includes options.keys, "Workers=COUNT"
    assert_includes options.keys, "Config=PATH"
    assert_includes options.keys, "Reactor=BOOL"
  end

  def test_run_serves_rack_app_with_options_and_shuts_down
    handler = Rackup::Handler.get("tana")
    app = lambda do |env|
      if env["tana.websocket"]
        env["tana.websocket"].accept
        body = lambda do |conn|
          msg = conn.read
          conn.write("ws:#{msg}") if msg
          conn.close
        end
        [200, {}, body]
      else
        [200, { "content-type" => "text/plain" }, ["hello #{env["PATH_INFO"]}"]]
      end
    end
    Dir.mktmpdir("tana-rackup") do |dir|
      socket = File.join(dir, "app.sock")
      started = Queue.new
      thread = Thread.new do
        handler.run(app, Unix: socket, Threads: "4:8", AccessLog: true, Trap: false) do |server|
          started << server
        end
      end
      server = started.pop(timeout: 5)
      refute_nil server, "handler did not start"
      assert_equal 8, server.config.max_threads
      refute_nil server.config.access_log
      sleep 0.01 until File.exist?(socket)

      client = Tana::Client.unix(socket)
      begin
        client.start
        response = client.request("GET", "/rackup")

        assert_equal 200, response.status
        assert_equal "hello /rackup", response.body
      ensure
        client.close
      end

      # Verify HTTP/1.1 requests work by default through Rackup::Handler::Tana.
      raw_http1 = UNIXSocket.new(socket)
      begin
        raw_http1.write("GET /direct HTTP/1.1\r\nHost: example.test\r\nConnection: close\r\n\r\n")
        reply = raw_http1.read
        assert_includes reply, "HTTP/1.1 200 OK"
        assert_includes reply, "hello /direct"
      ensure
        raw_http1.close
      end

      # Verify HTTP/1.1 WebSocket upgrade works on the same socket.
      raw = UNIXSocket.new(socket)
      begin
        raw.write(
          "GET /cable HTTP/1.1\r\nHost: example.test\r\nUpgrade: websocket\r\n" \
          "Connection: Upgrade\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n" \
          "Sec-WebSocket-Version: 13\r\n\r\n",
        )
        head = raw.readpartial(4096)
        assert_includes head, "HTTP/1.1 101 Switching Protocols"
      ensure
        raw.close
      end

      handler.shutdown
      assert thread.join(5.0), "handler did not shut down"
    end
  end

  def test_run_with_reactor_serves_http1_and_http2
    handler = Rackup::Handler.get("tana")
    app = ->(env) { [200, { "content-type" => "text/plain" }, ["#{env["SERVER_PROTOCOL"]} #{env["PATH_INFO"]}"]] }
    Dir.mktmpdir("tana-rackup-reactor") do |dir|
      socket = File.join(dir, "app.sock")
      started = Queue.new
      thread = Thread.new do
        handler.run(app, Unix: socket, Reactor: true, Trap: false) do |server|
          started << server
        end
      end
      server = started.pop(timeout: 5)
      assert_kind_of Tana::Server::Reactor, server
      sleep(0.01) until File.exist?(socket)

      client = Tana::Client.unix(socket)
      begin
        client.start
        response = client.request("GET", "/h2")
        assert_equal [200, "HTTP/2 /h2"], [response.status, response.body]
      ensure
        client.close
      end

      raw = UNIXSocket.new(socket)
      begin
        raw.write("GET /h1 HTTP/1.1\r\nHost: example.test\r\nConnection: close\r\n\r\n")
        reply = raw.read
        assert_includes reply, "HTTP/1.1 200 OK"
        assert_includes reply, "HTTP/1.1 /h1"
      ensure
        raw.close
      end

      handler.shutdown
      assert thread.join(5.0), "reactor handler did not shut down"
    end
  end

  def test_run_with_workers_starts_cluster
    handler = Rackup::Handler.get("tana")
    app = ->(_env) { [200, { "content-type" => "text/plain" }, [Process.pid.to_s]] }
    Dir.mktmpdir("tana-rackup-cluster") do |dir|
      socket = File.join(dir, "app.sock")
      started = Queue.new
      thread = Thread.new do
        handler.run(app, Unix: socket, Workers: 2, Reactor: true, Trap: false) do |cluster|
          cluster.config.goaway_delay = 0.0
          cluster.config.drain_timeout = 2.0
          started << cluster
        end
      end
      cluster = started.pop(timeout: 5)
      assert_kind_of Tana::Server::Cluster, cluster
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 5.0
      sleep(0.02) until (File.socket?(socket) && cluster.worker_pids.size == 2) || Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
      assert_equal 2, cluster.worker_pids.size

      raw = UNIXSocket.new(socket)
      begin
        raw.write("GET / HTTP/1.1\r\nHost: example.test\r\nConnection: close\r\n\r\n")
        reply = raw.read
        assert_includes reply, "HTTP/1.1 200 OK"
        _, body = reply.split("\r\n\r\n", 2)
        assert_includes cluster.worker_pids, body.to_i
      ensure
        raw.close
      end

      handler.shutdown
      assert thread.join(10.0), "cluster handler did not shut down"
    end
  end

  def test_tana_configure_and_config_file_in_rackup_handler
    Tana.reset_config!
    assert_equal :threaded, Tana.config.mode
    Tana.configure do |config|
      config.mode = :reactor
      config.max_threads = 6
      config.health_path = "/ready"
    end
    assert_equal :reactor, Tana.config.mode
    assert Tana.config.reactor
    assert_raises(ArgumentError) { Tana.config.mode = :bogus }

    handler = Rackup::Handler.get("tana")
    app = ->(env) { [200, { "content-type" => "text/plain" }, [env["PATH_INFO"]]] }
    Dir.mktmpdir("tana-rackup-config") do |dir|
      socket = File.join(dir, "app.sock")
      started = Queue.new
      thread = Thread.new do
        handler.run(app, Unix: socket, Trap: false) do |server|
          started << server
        end
      end
      server = started.pop(timeout: 5)
      assert_kind_of Tana::Server::Reactor, server
      assert_equal 6, server.config.max_threads
      assert_equal "/ready", server.config.health_path
      handler.shutdown
      assert thread.join(5.0), "handler did not shut down"

      # Explicit Rackup option overrides Tana.config.mode = :reactor.
      cfg_file = File.join(dir, "tana.rb")
      File.write(cfg_file, "Tana.configure { |c| c.mode = :reactor; c.max_threads = 9 }\n")
      Tana.reset_config!
      started2 = Queue.new
      thread2 = Thread.new do
        handler.run(app, Unix: socket, Config: cfg_file, Reactor: false, Trap: false) do |server|
          started2 << server
        end
      end
      server2 = started2.pop(timeout: 5)
      assert_kind_of Tana::Server, server2
      assert_equal 9, server2.config.max_threads
      handler.shutdown
      assert thread2.join(5.0), "second handler did not shut down"

      # Auto-loads config/tana.rb from current directory when no Config: option is passed.
      FileUtils.mkdir_p(File.join(dir, "config"))
      log_path = File.join(dir, "access.log")
      File.write(
        File.join(dir, "config/tana.rb"),
        "Tana.configure { |c| c.mode = :reactor; c.health_path = '/auto'; c.access_log = #{log_path.inspect} }\n",
      )
      Tana.reset_config!
      Dir.chdir(dir) do
        started3 = Queue.new
        thread3 = Thread.new do
          handler.run(app, Unix: socket, Trap: false) do |server|
            started3 << server
          end
        end
        server3 = started3.pop(timeout: 5)
        assert_kind_of Tana::Server::Reactor, server3
        assert_equal "/auto", server3.config.health_path
        assert_kind_of Tana::Server::AccessLog, server3.config.access_log
        sleep(0.01) until File.exist?(socket)
        raw = UNIXSocket.new(socket)
        begin
          raw.write("GET /logged HTTP/1.1\r\nHost: example.test\r\nConnection: close\r\n\r\n")
          assert_includes raw.read, "HTTP/1.1 200 OK"
        ensure
          raw.close
        end
        handler.shutdown
        assert thread3.join(5.0), "third handler did not shut down"
        assert_includes File.read(log_path), "GET /logged status=200"
      end

      assert_raises(ArgumentError) { Tana::Server::AccessLog.build(123) }
    end
  ensure
    Tana.reset_config!
  end

  def test_rackup_handler_applies_shared_app_stack
    Tana.reset_config!
    handler = Rackup::Handler.get("tana")
    app = ->(_env) { [200, { "content-type" => "text/plain" }, ["hello " * 100]] }
    Dir.mktmpdir("tana-rackup-stack") do |dir|
      pub = File.join(dir, "public")
      FileUtils.mkdir_p(pub)
      File.write(File.join(pub, "asset.txt"), "from-public")
      socket = File.join(dir, "app.sock")

      Tana.configure do |config|
        config.public_dir = pub
        config.compress = true
        config.compress_min_size = 64
      end

      started = Queue.new
      thread = Thread.new do
        handler.run(app, Unix: socket, Trap: false) do |server|
          started << server
        end
      end
      started.pop(timeout: 5)
      sleep(0.01) until File.exist?(socket)

      client = Tana::Client.unix(socket)
      begin
        client.start
        static_resp = client.request("GET", "/asset.txt")
        assert_equal 200, static_resp.status
        assert_equal "from-public", static_resp.body

        gzip_resp = client.request("GET", "/dynamic", [["accept-encoding", "gzip"]])
        assert_equal 200, gzip_resp.status
        assert_equal "gzip", gzip_resp.fields["content-encoding"]
      ensure
        client.close
      end

      handler.shutdown
      assert thread.join(5.0), "handler did not shut down"
    end
  ensure
    Tana.reset_config!
  end
end
