require "support/server_helper"
require "rbconfig"
require "tana/cli/health"
require "tana/server/lifecycle"

class TestServerLifecycle < Minitest::Test
  include ServerTest

  def build(health_path: "/up")
    @app = App.new
    @dir = Dir.mktmpdir("tana-lifecycle")
    @path = File.join(@dir, "tana.sock")
    config = Tana::Server::Config.new
    config.health_path = health_path
    config.goaway_delay = 0.0
    config.drain_timeout = 2.0
    config.error_handler = ->(_error, _context) {}
    yield config if block_given?
    @server = Tana::Server.new(@app, config)
    @server.listen_unix(@path)
    @clients = []
  end

  def notify_socket
    path = File.join(@dir, "notify.sock")
    socket = Socket.new(:UNIX, :DGRAM)
    socket.bind(Socket.pack_sockaddr_un(path))
    [socket, path]
  end

  def messages(socket, count)
    Array.new(count) do
      raise "no notify message" unless socket.wait_readable(5)

      socket.recv(100)
    end
  end

  def test_ready_watchdog_and_stopping
    build
    socket, path = notify_socket
    file = File.join(@dir, "state")
    lifecycle = Tana::Server::Lifecycle.new(@server, notify_socket: path, watchdog_usec: 100_000, notify_file: file)
    thread = Thread.new { lifecycle.run(trap: false) }

    assert_equal ["READY=1", "WATCHDOG=1", "WATCHDOG=1"], messages(socket, 3)
    assert_equal "hello", client.request("GET", "/").body
    lifecycle.stop
    thread.join(5) or flunk("run did not return")

    assert_includes messages(socket, 1) + (socket.wait_readable(0.1) ? [socket.recv(100)] : []), "STOPPING=1"
    lines = File.readlines(file, chomp: true)
    assert_equal "READY=1", lines.first
    assert_equal "STOPPING=1", lines.last
    assert_includes lines, "WATCHDOG=1"
    assert_equal 0, @server.connection_count
    refute File.exist?(@path)
    socket.close
    @server = nil
  end

  def test_no_watchdog_message_while_a_request_is_stuck
    build { |config| config.stuck_after = 0.05 }
    socket, path = notify_socket
    lifecycle = Tana::Server::Lifecycle.new(@server, notify_socket: path, watchdog_usec: 60_000)
    thread = Thread.new { lifecycle.run(trap: false) }
    messages(socket, 2)
    one = client
    one.send_headers(1, [[":method", "GET"], [":scheme", "http"], [":authority", "localhost"], [":path", "/hold"]], true)
    @app.seen.pop
    sleep 0.15
    socket.recv(100) while socket.wait_readable(0)

    refute socket.wait_readable(0.2), "a watchdog message arrived"
    @app.release
    assert_equal ["WATCHDOG=1"], messages(socket, 1)
    lifecycle.stop
    thread.join(5)
    socket.close
    @server = nil
  end

  def test_the_process_title_shows_the_counters
    build
    title = $PROGRAM_NAME
    lifecycle = Tana::Server::Lifecycle.new(@server, watchdog_usec: 40_000)
    thread = Thread.new { lifecycle.run(trap: false) }
    sleep 0.05 until File.socket?(@path)
    client.request("GET", "/")
    sleep 0.15

    assert_equal "tana: connections 1/1 requests 0/1", `ps -o command= -p #{Process.pid}`.strip
    lifecycle.stop
    thread.join(5)
    Process.setproctitle(title)
    @server = nil
  end

  def test_health_check_and_the_tana_command
    build
    @server.start
    root = File.expand_path("../..", __dir__)
    tana = [RbConfig.ruby, "-I", File.join(root, "lib"), File.join(root, "exe/tana")]

    assert Tana::CLI::Health.check(@path, "", 0, "/up", 2.0)
    refute Tana::CLI::Health.check(@path, "", 0, "/raise", 2.0)
    refute Tana::CLI::Health.check(File.join(@dir, "absent.sock"), "", 0, "/up", 2.0)
    assert system(*tana, "health", "--unix", @path)
    refute system(*tana, "health", "--unix", @path, "--path", "/raise")
    refute system(*tana, "health", "--unix", File.join(@dir, "absent.sock"))
    refute system(*tana, "bogus", err: File::NULL)
    port = @server.listen_tcp("127.0.0.1", 0)
    @server.start
    assert system(*tana, "health", "--port", port.to_s, "--timeout", "2")
  end

  def tana(*arguments, **options)
    root = File.expand_path("../..", __dir__)
    [RbConfig.ruby, "-I", File.join(root, "lib"), File.join(root, "exe/tana"), *arguments]
  end

  def serve(app, *arguments, env: {}, name: "app.rb")
    @serve_dir = Dir.mktmpdir("tana-serve")
    file = File.join(@serve_dir, name)
    File.write(file, app)
    socket = File.join(@serve_dir, "tana.sock")
    log = File.join(@serve_dir, "log")
    pid = Process.spawn(env, *tana("serve", file, "--unix", socket, *arguments), out: [log, "a"], err: [:child, :out])
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 5
    sleep 0.02 until File.socket?(socket) || Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
    one = Tana::Client.unix(socket)
    one.start
    yield one, pid
    Process.kill("TERM", pid)
    _, status = Process.wait2(pid)
    one.close
    [status.exitstatus, File.read(log)]
  ensure
    FileUtils.remove_entry(@serve_dir)
  end

  ECHO_APP = <<~RUBY.freeze
    class Echo
      def call(request, response)
        response.deliver("timeslice=\#{ENV["RUBY_THREAD_TIMESLICE"].inspect} threads=\#{Tana.config.max_threads} path=\#{request.path}")
      end
    end
    Tana.app = Echo.new
    Tana.config.max_threads = 7
    Tana.config.goaway_delay = 0.0
  RUBY

  def free_port
    server = TCPServer.new("127.0.0.1", 0)
    port = server.local_address.ip_port
    server.close
    port
  end

  # One process with two UNIX sockets, an IPv4 and an IPv6 TCP
  # listener: --unix, --port and three --listen options.
  def test_tana_serve_with_several_listeners
    ports = Array.new(3) { free_port }
    second = nil
    status, log = serve(ECHO_APP, "--port", ports[0].to_s, "--listen", "127.0.0.1:#{ports[1]}", "--listen", "[::1]:#{ports[2]}",
                        "--listen", "unix:#{File.join(Dir.tmpdir, "tana-second-#{$$}.sock")}") do |one, _|
      second = File.join(Dir.tmpdir, "tana-second-#{$$}.sock")

      assert_equal "path=/a", one.request("GET", "/a").body[/path=.*/]
      [Tana::Client.unix(second), Tana::Client.tcp("127.0.0.1", ports[0]), Tana::Client.tcp("127.0.0.1", ports[1]), Tana::Client.tcp("::1", ports[2])].each do |client|
        client.start

        assert_equal "path=/b", client.request("GET", "/b").body[/path=.*/]
        client.close
      end
    end

    assert_equal 0, status
    assert_includes log, "tana: listening on 127.0.0.1:#{ports[0]}\n"
    assert_includes log, "tana: listening on 127.0.0.1:#{ports[1]}\n"
    assert_includes log, "tana: listening on [::1]:#{ports[2]}\n"
    assert_includes log, "tana: listening on #{second}\n"
    refute File.exist?(second), "the UNIX socket file is removed at the stop"
  end

  # --host takes an IPv6 address bare and in brackets, for serve and
  # for health.
  def test_tana_serve_and_health_over_ipv6
    begin
      TCPServer.new("::1", 0).close
    rescue SystemCallError, SocketError
      skip "the machine has no IPv6 loopback address"
    end
    ports = [free_port, free_port]
    status, log = serve(ECHO_APP, "--host", "::1", "--port", ports[0].to_s, "--listen", "[::1]:#{ports[1]}", "--health-path", "/up") do |_, _|
      one = Tana::Client.tcp("::1", ports[0])
      one.start

      assert_equal "path=/v6", one.request("GET", "/v6").body[/path=.*/]
      one.close
      assert system(*tana("health", "--host", "::1", "--port", ports[0].to_s))
      assert system(*tana("health", "--host", "[::1]", "--port", ports[1].to_s))
      refute system(*tana("health", "--host", "127.0.0.1", "--port", ports[0].to_s, "--timeout", "1"))
    end

    assert_equal 0, status
    assert_includes log, "tana: listening on [::1]:#{ports[0]}\n"
  end

  def test_tana_serve_with_a_wrong_listen_value
    file = File.join(Dir.mktmpdir("tana-serve"), "app.rb")
    File.write(file, ECHO_APP)
    ["9292", "host:", ":80", "unix:", "[::1]", "a:b", "h:99999", "[::1:80"].each do |value|
      out = IO.popen([*tana("serve", file, "--listen", value), { err: [:child, :out] }], &:read)

      assert_equal 2, $?.exitstatus, value
      assert_includes out, "--listen takes unix:PATH, fd://N, HOST:PORT or [ADDRESS]:PORT", value
    end
    # An address that cannot be bound.
    out = IO.popen([*tana("serve", file, "--listen", "192.0.2.1:1", "--timeslice", "0"), { err: [:child, :out] }], &:read)

    assert_equal 1, $?.exitstatus
    assert_includes out, "tana: cannot listen on 192.0.2.1:1: "
  ensure
    FileUtils.remove_entry(File.dirname(file)) if file
  end

  def test_tana_serve
    status, log = serve(ECHO_APP, "--health-path", "/up", "--access-log", env: { "RUBY_THREAD_TIMESLICE" => nil }) do |one, _|
      assert_equal 'timeslice="10" threads=7 path=/a', one.request("GET", "/a").body
      assert_equal 200, one.request("GET", "/up").status
    end

    assert_equal 0, status
    assert_match(/^tana: listening on .*tana\.sock$/, log)
    assert_match(%r{^connection=1 stream=1 address=- GET /a status=200 bytes=\d+ }, log)
  end

  RACK_APP = <<~CONFIG.freeze
    use Rack::ContentLength
    run lambda { |env|
      body = env["PATH_INFO"] == "/bad" ? "not an array" : ["rack \#{env["SERVER_PROTOCOL"]} \#{env["rack.url_scheme"]} \#{env["PATH_INFO"]}"]
      [200, { "content-type" => "text/plain" }, body]
    }
  CONFIG

  def rack_available?
    require "rack"
    true
  rescue LoadError
    false
  end

  def test_tana_serve_config_ru
    skip "the rack gem is not installed" unless rack_available?

    status, log = serve(RACK_APP, "--access-log", name: "config.ru") do |one, _|
      response = one.request("GET", "/a", [[":scheme", "https"]])

      assert_equal [200, "rack HTTP/2 http /a", "19"], [response.status, response.body, response.fields["content-length"]]
    end

    assert_equal 0, status
    assert_match(%r{ GET /a status=200 }, log)
  end

  # --lint wraps the Rack app in Rack::Lint, which raises for a body
  # that is a String.
  def test_tana_serve_config_ru_with_lint
    skip "the rack gem is not installed" unless rack_available?

    _, log = serve(RACK_APP, "--lint", name: "config.ru") do |one, _|
      assert_equal 200, one.request("GET", "/a").status
      assert_equal 500, one.request("GET", "/bad").status
    end

    assert_includes log, "Rack::Lint::LintError"
  end

  def test_tana_serve_timeslice_and_threads_options
    serve(ECHO_APP, "--timeslice", "25", "--threads", "3", env: { "RUBY_THREAD_TIMESLICE" => nil }) do |one, _|
      assert_equal 'timeslice="25" threads=3 path=/', one.request("GET", "/").body
    end
    serve(ECHO_APP, "--timeslice", "0", env: { "RUBY_THREAD_TIMESLICE" => nil }) do |one, _|
      assert_equal "timeslice=nil threads=7 path=/", one.request("GET", "/").body
    end
    serve(ECHO_APP, env: { "RUBY_THREAD_TIMESLICE" => "50" }) do |one, _|
      assert_equal 'timeslice="50" threads=7 path=/', one.request("GET", "/").body
    end
  end

  def test_tana_serve_errors
    dir = Dir.mktmpdir("tana-serve")
    file = File.join(dir, "empty.rb")
    File.write(file, "")

    refute system(*tana("serve", file, "--timeslice", "0"), err: File::NULL)
    assert_equal 2, system(*tana("serve"), err: File::NULL) ? 0 : $?.exitstatus
    assert_equal 2, system(*tana("serve", file, "--bogus"), err: File::NULL) ? 0 : $?.exitstatus
    assert_equal 2, system(*tana("serve", file, "--proxy-header", "forwarded"), err: File::NULL) ? 0 : $?.exitstatus
    assert_equal 2, system(*tana("serve", file, "--trust-proxy", "unix", "--proxy-header", "bogus"), err: File::NULL) ? 0 : $?.exitstatus
    assert_equal 2, system(*tana("serve", file, "--trust-proxy", "not-an-ip"), err: File::NULL) ? 0 : $?.exitstatus
    assert_equal 2, system(*tana("health"), err: File::NULL) ? 0 : $?.exitstatus
    FileUtils.remove_entry(dir)
  end

  def test_tana_serve_trust_proxy_options
    app = <<~RUBY
      class ShowRemote
        def call(request, response)
          response.deliver(request.remote_address.to_s)
        end
      end
      Tana.app = ShowRemote.new
      Tana.config.goaway_delay = 0.0
    RUBY

    status, = serve(app, "--trust-proxy", "unix", "--trust-proxy", "10.0.0.0/8", "--timeslice", "0") do |one, _|
      response = one.request("GET", "/", [["forwarded", "for=198.51.100.7, for=10.1.2.3"]])
      assert_equal 200, response.status
      assert_equal "198.51.100.7", response.body
    end
    assert_equal 0, status

    status, = serve(app, "--trust-proxy", "unix", "--proxy-header", "x-forwarded-for", "--timeslice", "0") do |one, _|
      response = one.request("GET", "/", [["x-forwarded-for", "203.0.113.9"]])
      assert_equal 200, response.status
      assert_equal "203.0.113.9", response.body
    end
    assert_equal 0, status
  end

  def test_tana_serve_reactor_serves_http2_and_http1
    app = <<~RUBY
      class ReactorServeApp
        def call(request, response)
          response.deliver("\#{request.http_version} \#{request.path}")
        end
      end
      Tana.app = ReactorServeApp.new
      Tana.config.goaway_delay = 0.0
    RUBY

    status, = serve(app, "--reactor") do |one, _|
      response = one.request("GET", "/h2")
      assert_equal [200, "HTTP/2 /h2"], [response.status, response.body]

      raw = UNIXSocket.new(File.join(@serve_dir, "tana.sock"))
      begin
        raw.write("GET /h1 HTTP/1.1\r\nHost: example.test\r\nConnection: close\r\n\r\n")
        reply = raw.read
        assert_includes reply, "HTTP/1.1 200 OK"
        assert_includes reply, "HTTP/1.1 /h1"
      ensure
        raw.close
      end
    end
    assert_equal 0, status
  end

  def test_tana_serve_reads_mode_and_workers_from_config_file_and_initializer
    app = <<~RUBY
      class ConfigApp
        def call(request, response)
          response.deliver("\#{request.http_version} \#{Process.pid} \#{Tana.config.mode}")
        end
      end
      Tana.app = ConfigApp.new
      Tana.config.goaway_delay = 0.0
      Tana.config.drain_timeout = 2.0
    RUBY

    # 1. Explicit --config sets mode = :reactor, workers = 2, and fork-safe access_log file path before loading app.
    Dir.mktmpdir("tana-cfg") do |dir|
      cfg = File.join(dir, "tana.rb")
      access_path = File.join(dir, "access.log")
      File.write(
        cfg,
        "Tana.configure { |c| c.mode = :reactor; c.workers = 2; c.preload = true; c.access_log = #{access_path.inspect} }\n",
      )
      status, log = serve(app, "--config", cfg) do |one, pid|
        response = one.request("GET", "/cfg-hit")
        assert_equal 200, response.status
        assert_includes response.body, "HTTP/2 "
        assert_includes response.body, " reactor"
        refute_equal pid.to_s, response.body.split(" ")[1]

        raw = UNIXSocket.new(File.join(@serve_dir, "tana.sock"))
        begin
          raw.write("GET / HTTP/1.1\r\nHost: example.test\r\nConnection: close\r\n\r\n")
          assert_includes raw.read, "HTTP/1.1 "
        ensure
          raw.close
        end
      end
      assert_equal 0, status
      assert_includes log, "tana: mode=reactor workers=2\n"
      assert_includes File.read(access_path), "GET /cfg-hit status=200"
    end

    # 2. Tana.configure inside app file (like a Rails initializer) sets mode = :reactor and workers = 2.
    init_app = <<~RUBY
      Tana.configure do |config|
        config.mode = :reactor
        config.workers = 2
        config.goaway_delay = 0.0
        config.drain_timeout = 2.0
      end
      class InitApp
        def call(request, response)
          response.deliver("\#{request.http_version} \#{Process.pid}")
        end
      end
      Tana.app = InitApp.new
    RUBY

    status2, = serve(init_app, "--timeslice", "0") do |one, pid|
      response = one.request("GET", "/")
      assert_equal 200, response.status
      assert_includes response.body, "HTTP/2 "
      refute_equal pid.to_s, response.body.split(" ")[1]
    end
    assert_equal 0, status2

    # 3. Non-preloaded cluster (--workers 2) still picks up mode = :reactor set by the app/initializer.
    status3, = serve(init_app, "--workers", "2", "--timeslice", "0") do |one, pid|
      response = one.request("GET", "/")
      assert_equal 200, response.status
      assert_includes response.body, "HTTP/2 "
      refute_equal pid.to_s, response.body.split(" ")[1]

      raw = UNIXSocket.new(File.join(@serve_dir, "tana.sock"))
      begin
        raw.write("GET / HTTP/1.1\r\nHost: example.test\r\nConnection: close\r\n\r\n")
        assert_includes raw.read, "HTTP/1.1 "
      ensure
        raw.close
      end
    end
    assert_equal 0, status3
  end

  def test_sigterm_drains_a_server_process
    dir = Dir.mktmpdir("tana-process")
    path = File.join(dir, "tana.sock")
    state = File.join(dir, "state")
    root = File.expand_path("../..", __dir__)
    script = <<~RUBY
      require "tana/server/lifecycle"
      app = Object.new
      def app.call(request, response) = response.deliver("pid \#{Process.pid}")
      config = Tana::Server::Config.new
      config.goaway_delay = 0.0
      server = Tana::Server.new(app, config)
      server.listen_unix(ARGV[0])
      Tana::Server::Lifecycle.new(server, notify_file: ARGV[1]).run
    RUBY
    pid = Process.spawn(RbConfig.ruby, "-I", File.join(root, "lib"), "-e", script, path, state)
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 5
    sleep 0.02 until File.exist?(state) || Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
    one = Tana::Client.unix(path)
    one.start

    assert_equal "pid #{pid}", one.request("GET", "/").body
    Process.kill("TERM", pid)
    _, status = Process.wait2(pid)
    assert_equal 0, status.exitstatus
    assert_equal ["READY=1", "STOPPING=1"], File.readlines(state, chomp: true)
    assert_equal Tana::HTTP2::Frame::NO_ERROR, one.tap(&:read_to_close).goaway_code
    one.close
    FileUtils.remove_entry(dir)
  end
end
