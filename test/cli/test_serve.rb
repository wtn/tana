require "support/server_helper"
require "support/tls_helper"
require "open3"
require "rbconfig"
require "stringio"
require "tana/cli/command"
require "tana/cli/health"
require "tana/server/control"
require "tana/server/lifecycle"
require "tana/server/tls"

class TestCLIServe < Minitest::Test
  include ServerTest
  include TLSTest

  def tana(*arguments, **options)
    root = File.expand_path("../..", __dir__)
    [RbConfig.ruby, "-I", File.join(root, "lib"), File.join(root, "exe/tana"), *arguments]
  end

  def accepts?(path)
    UNIXSocket.new(path).close
    true
  rescue Errno::ENOENT, Errno::ECONNREFUSED, Errno::EACCES
    false
  end

  def serve(app, *arguments, env: {}, name: "app.rb", connect: true)
    @serve_dir = Dir.mktmpdir("tana-serve")
    file = File.join(@serve_dir, name)
    File.write(file, app)
    socket = File.join(@serve_dir, "tana.sock")
    log = File.join(@serve_dir, "log")
    pid = Process.spawn(env, *tana("serve", file, "--unix", socket, *arguments), out: [log, "a"], err: [:child, :out])
    begin
      # The file exists before its mode is set and the socket listens.
      wait_until { accepts?(socket) }
      one = Tana::Client.unix(socket) if connect
      one&.start
      yield one, pid
    ensure
      Process.kill("TERM", pid)
      _, status = Process.wait2(pid)
      one&.close
    end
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
    assert_match(%r{^connection=\d+ stream=1 address=- GET /a status=200 bytes=\d+ }, log)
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

  def test_tana_serve_config_ru_without_rack_gem
    Dir.mktmpdir("tana-ru-standalone") do |dir|
      ru = File.join(dir, "config.ru")
      socket = File.join(dir, "tana.sock")
      File.write(ru, <<~RUBY)
        Tana.config.goaway_delay = 0.0
        map "/items" do
          run ->(env) { [200, { "content-type" => "text/plain" }, ["items:\#{env["PATH_INFO"]}:rack=\#{defined?(::Rack).inspect}"]] }
        end
      RUBY
      env = { "GEM_HOME" => dir, "GEM_PATH" => dir, "RUBYOPT" => "--disable-gems", "BUNDLE_GEMFILE" => nil }
      lib = File.expand_path("../../lib", __dir__)
      exe = File.expand_path("../../exe/tana", __dir__)

      lint_out, lint_status = Open3.capture2e(env, RbConfig.ruby, "--disable-gems", "-I", lib, exe, "serve", ru, "--unix", socket, "--lint")
      assert_equal 1, lint_status.exitstatus
      assert_includes lint_out, "--lint requires the rack gem"

      r, w = IO.pipe
      pid = Process.spawn(env, RbConfig.ruby, "--disable-gems", "-I", lib, exe, "serve", ru, "--unix", socket, out: w, err: w)
      w.close
      begin
        wait_until { accepts?(socket) }
        client = Tana::Client.unix(socket)
        client.start
        response = client.request("GET", "/items/42")
        assert_equal [200, "items:/42:rack=nil"], [response.status, response.body]
        client.close
      ensure
        Process.kill("TERM", pid) rescue nil
        _, status = Process.waitpid2(pid)
        out = r.read
        r.close
        assert_equal 0, status.exitstatus, out
      end
    end
  end

  def test_tana_serve_turns_yjit_on_unless_told_otherwise
    skip "Ruby without YJIT" unless defined?(RubyVM::YJIT)

    app = <<~RUBY
      Tana.app = ->(_request, response) { response.deliver("yjit=\#{RubyVM::YJIT.enabled?}") }
      Tana.config.goaway_delay = 0.0
    RUBY
    unset = { "RUBY_YJIT_ENABLE" => nil, "RUBYOPT" => nil }
    [
      [[], unset, true],
      [["--reactor"], unset, true],
      [["--workers", "2"], unset, true],
      [["--no-yjit"], unset, false],
      [["--workers", "2", "--no-yjit"], unset, false],
      [[], unset.merge("RUBY_YJIT_ENABLE" => "0"), false],
      [[], unset.merge("RUBYOPT" => "--disable-yjit"), false],
      [["--reactor"], unset.merge("RUBYOPT" => "-w --disable=yjit"), false],
      [[], unset.merge("RUBYOPT" => "--disable=frozen-string-literal,yjit"), false],
      [[], unset.merge("RUBYOPT" => "--disable-frozen-string-literal"), true],
      [[], unset.merge("RUBYOPT" => "--yjit-disable"), false],
      [[], unset.merge("RUBYOPT" => "--yjit"), true],
    ].each do |arguments, env, expected|
      serve(app, *arguments, env: env) do |one, _|
        assert_equal "yjit=#{expected}", one.request("GET", "/").body, arguments.inspect
      end
    end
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
    assert_equal 2, system(*tana("serve", file, "--trust-proxy", "unix"), err: File::NULL) ? 0 : $?.exitstatus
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

    status, = serve(app, "--trust-proxy", "unix", "--trust-proxy", "10.0.0.0/8", "--proxy-header", "forwarded", "--timeslice", "0") do |one, _|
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

  def http1_reply
    UNIXSocket.open(File.join(@serve_dir, "tana.sock")) do |socket|
      socket.write("GET /h1 HTTP/1.1\r\nHost: example.test\r\nConnection: close\r\n\r\n")
      socket.read
    end
  end

  def test_h1_rejects_http2
    [[], ["--reactor"], ["--workers", "2"]].each do |flags|
      serve(ECHO_APP, "--h1", *flags, connect: false) do
        assert_includes http1_reply, "path=/h1"
        UNIXSocket.open(File.join(@serve_dir, "tana.sock")) do |socket|
          socket.write(Tana::HTTP2::Frame::PREFACE)
          assert socket.wait_readable(2)
          assert_nil socket.read(1), flags.inspect
        end
      end
    end
  end

  def test_h2c_overrides_http1_defaults
    app = ECHO_APP + "Tana.config.http1 = true\n"
    [[], ["--reactor"], ["--reactor", "--workers", "2"]].each do |flags|
      serve(app, "--h2c", *flags) do |client, _|
        assert_equal 200, client.request("GET", "/h2").status
        assert_includes http1_reply, "426 Upgrade Required", flags.inspect
      end
    end
  end

  def test_tana_serve_h1_and_h2c
    assert_dual_protocol_server("--h1", "--h2c")
  end

  def test_tana_serve_reactor_serves_http2_and_http1
    assert_dual_protocol_server("--reactor")
  end

  def assert_dual_protocol_server(*flags)
    app = <<~RUBY
      class ReactorServeApp
        def call(request, response)
          response.deliver("\#{request.http_version} \#{request.path}")
        end
      end
      Tana.app = ReactorServeApp.new
      Tana.config.goaway_delay = 0.0
    RUBY

    status, = serve(app, *flags) do |one, _|
      response = one.request("GET", "/h2")
      assert_equal [200, "HTTP/2 /h2"], [response.status, response.body]

      reply = http1_reply
      assert_includes reply, "HTTP/1.1 200 OK"
      assert_includes reply, "HTTP/1.1 /h1"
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

  def test_serve_rejects_health_only_options
    old_err = $stderr
    $stderr = StringIO.new
    begin
      code_ca = Tana::CLI::Command.run(["serve", "nonexistent_app.rb", "--timeslice", "0", "--tls-ca", "ca.pem"], "tana")
      code_tls = Tana::CLI::Command.run(["serve", "nonexistent_app.rb", "--timeslice", "0", "--tls"], "tana")
    ensure
      $stderr = old_err
    end
    assert_equal 2, code_ca
    assert_equal 2, code_tls
  end

  def run_cli_subprocess(argv, timeout: 0.45)
    root = File.expand_path("../..", __dir__)
    rd, wr = IO.pipe
    pid = fork do
      rd.close
      $stdout.reopen(File::NULL, "w")
      $stderr.reopen(wr)
      wr.close
      code = Tana::CLI::Command.run(argv, File.join(root, "exe/tana"))
      exit!(code.is_a?(Integer) ? code : 1)
    rescue SystemExit => e
      exit!(e.status)
    rescue Exception => e
      $stderr.write("#{e.class}: #{e.message}\n")
      exit!(99)
    end
    wr.close
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + timeout
    status = nil
    while Process.clock_gettime(Process::CLOCK_MONOTONIC) < deadline
      _, st = Process.waitpid2(pid, Process::WNOHANG)
      if st
        status = st
        break
      end
      sleep(0.01)
    end
    unless status
      Process.kill("KILL", pid)
      _, status = Process.waitpid2(pid)
      err = rd.read
      rd.close
      return [:did_not_exit, err]
    end
    err = rd.read
    rd.close
    [status.exitstatus, err]
  end

  def test_health_http2_sends_https_scheme_authority_and_sni_with_tls_insecure
    key_def = OpenSSL::PKey::EC.generate("prime256v1")
    cert_def = TLSTest.certificate("/CN=wrong.example.test", key_def, nil, nil, false)
    key_app = OpenSSL::PKey::EC.generate("prime256v1")
    cert_app = TLSTest.certificate("/CN=app.example.test", key_app, nil, nil, false)
    ctx_def = Tana::Server::TLS.context(cert_def.to_pem, key_def.to_pem)
    ctx_app = Tana::Server::TLS.context(cert_app.to_pem, key_app.to_pem)
    sni_seen = nil
    Tana::Server::TLS.sni(ctx_def, { "app.example.test" => ctx_app })
    orig_cb = ctx_def.servername_cb
    ctx_def.servername_cb = proc do |ssl, name|
      sni_seen = name
      orig_cb.call(ssl, name)
    end

    app = lambda do |req, res|
      if req.scheme == "https" && req.authority&.start_with?("app.example.test")
        res.deliver("ok")
      else
        res.status = 421
        res.deliver("misdirected")
      end
    end
    srv = Tana::Server.new(app, Tana::Server::Config.new)
    port = Tana::Server::TLS.listen(srv, "127.0.0.1", 0, ctx_def)
    srv.start

    ok = Tana::CLI::Health.check(
      nil,
      "127.0.0.1",
      port,
      "/up",
      2.0,
      tls: true,
      tls_insecure: true,
      tls_sni: "app.example.test",
      http1: false,
    )
    assert_equal "app.example.test", sni_seen, "CLI::Health suppressed SNI under tls_insecure: true"
    assert ok, "CLI::Health over HTTP/2 TLS sent :scheme http / :authority localhost instead of https / app.example.test"
  ensure
    srv&.stop(1.0)
  end

  def test_serve_unix_mode
    serve(ECHO_APP, "--unix-mode", "0660") do
      assert_equal 0o660, File.stat(File.join(@serve_dir, "tana.sock")).mode & 0o777
    end

    code, = run_cli_subprocess(["serve", "app.rb", "--unix-mode", "0680"])
    assert_equal 2, code
  end

  def test_serve_rejects_non_numeric_port_and_zero_threads
    Dir.mktmpdir("tana-cli-port") do |dir|
      app = File.join(dir, "config.ru")
      File.write(app, "run ->(_env) { [200, {}, ['ok']] }\n")

      code_port, = run_cli_subprocess(["serve", app, "--timeslice", "0", "--port", "abc"])
      assert_equal 2, code_port, "tana serve --port abc returned #{code_port.inspect} instead of exiting 2"

      code_threads, = run_cli_subprocess(["serve", app, "--timeslice", "0", "--port", "0", "--threads", "0"])
      assert_equal 2, code_threads, "tana serve --threads 0 returned #{code_threads.inspect} instead of exiting 2"
    end
  end

  def test_serve_rejects_proxy_protocol_without_trusted_proxy
    Dir.mktmpdir("tana-cli-pp") do |dir|
      app = File.join(dir, "config.ru")
      cert = File.join(dir, "cert.pem")
      key = File.join(dir, "key.pem")
      File.write(app, "run ->(_env) { [200, {}, ['ok']] }\n")
      File.write(cert, certificates[:chain])
      File.write(key, certificates[:key])

      code, = run_cli_subprocess(["serve", app, "--timeslice", "0", "--port", "0", "--tls-cert", cert, "--tls-key", key, "--proxy-protocol"])
      assert_equal 2, code, "tana serve --proxy-protocol without --trust-proxy returned #{code.inspect} instead of exiting 2"
    end
  end

  def test_ctl_accepts_action_before_unix_option
    Dir.mktmpdir("tana-cli-ctl") do |dir|
      ctrl_path = File.join(dir, "ctrl.sock")
      srv = Tana::Server.new(->(_, res) { res.deliver("ok") }, Tana::Server::Config.new)
      ctrl = Tana::Server::Control.new(ctrl_path, server: srv)
      ctrl.start
      begin
        code, err = run_cli_subprocess(["ctl", "status", "--unix", ctrl_path])
        assert_equal 0, code, "`tana ctl status --unix PATH` failed with #{code}: #{err}"
      ensure
        ctrl.stop
      end
    end
  end

  def test_serve_rejects_invalid_redirect_http_port
    Dir.mktmpdir("tana-cli-redir") do |dir|
      app = File.join(dir, "config.ru")
      cert = File.join(dir, "cert.pem")
      key = File.join(dir, "key.pem")
      File.write(app, "run ->(_env) { [200, {}, ['ok']] }\n")
      File.write(cert, certificates[:chain])
      File.write(key, certificates[:key])

      code_abc, = run_cli_subprocess(["serve", app, "--timeslice", "0", "--port", "0", "--tls-cert", cert, "--tls-key", key, "--redirect-http", "abc"])
      assert_equal 2, code_abc, "tana serve --redirect-http abc returned #{code_abc.inspect} instead of exiting 2"

      code_high, = run_cli_subprocess(["serve", app, "--timeslice", "0", "--port", "0", "--tls-cert", cert, "--tls-key", key, "--redirect-http", "70000"])
      assert_equal 2, code_high, "tana serve --redirect-http 70000 returned #{code_high.inspect} instead of exiting 2"
    end
  end
end
