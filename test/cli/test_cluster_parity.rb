require "test_helper"
require "support/tls_helper"
require "json"
require "openssl"
require "rbconfig"
require "socket"
require "tmpdir"
require "fileutils"
require "tana/client"
require "tana/server/cluster"
require "tana/server/control"
require "tana/server/tls"

class TestClusterParity < Minitest::Test
  include TanaTest
  include TLSTest

  def setup
    @dir = Dir.mktmpdir("tana-cluster-parity")
    @socket = File.join(@dir, "cluster.sock")
    @state = File.join(@dir, "state")
  end

  def teardown
    FileUtils.remove_entry(@dir) if @dir && Dir.exist?(@dir)
  end

  def wait_for_file(path, pattern = nil, timeout = 10.0)
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + timeout
    while Process.clock_gettime(Process::CLOCK_MONOTONIC) < deadline
      if File.exist?(path)
        content = File.read(path)
        return content if !content.empty? && (pattern.nil? || content[pattern])
      end
      sleep(0.02)
    end
    flunk "timed out waiting for #{path} (#{pattern.inspect})"
  end

  def make_cert_pair(cn)
    ca_key = OpenSSL::PKey::EC.generate("prime256v1")
    ca = TLSTest.certificate("/CN=#{cn} CA", ca_key, nil, nil, true)
    key = OpenSSL::PKey::EC.generate("prime256v1")
    leaf = OpenSSL::X509::Certificate.new
    leaf.version = 2
    leaf.serial = 2
    leaf.subject = OpenSSL::X509::Name.parse("/CN=#{cn}")
    leaf.issuer = ca.subject
    leaf.public_key = key
    leaf.not_before = Time.now - 60
    leaf.not_after = Time.now + 3600
    leaf.sign(ca_key, "SHA256")
    [leaf.to_pem + ca.to_pem, key.to_pem]
  end

  def test_cluster_sighup_reloads_tls_and_sigttin_dumps_worker_threads
    c1_pem, k1_pem = make_cert_pair("v1.test")
    c2_pem, k2_pem = make_cert_pair("v2.test")
    cert_path = File.join(@dir, "cert.pem")
    key_path = File.join(@dir, "key.pem")
    File.write(cert_path, c1_pem)
    File.write(key_path, k1_pem)
    dump_file = File.join(@dir, "dump.log")
    port_file = File.join(@dir, "port")

    pid = fork do
      config = Tana::Server::Config.new
      config.goaway_delay = 0.0
      config.drain_timeout = 1.0
      config.metrics_path = "/metrics"
      app = lambda do |_req, res|
        res.deliver("ok")
      end
      load_ctx = lambda do
        Tana::Server::TLS.context(File.read(cert_path), File.read(key_path))
      end
      dump_io = File.open(dump_file, "a")
      dump_io.sync = true
      cluster = Tana::Server::Cluster.new(
        workers: 1,
        app: app,
        config: config,
        notify_file: @state,
        on_reload_tls: load_ctx,
        dump_io: dump_io,
      )
      port = cluster.listen_tls("127.0.0.1", 0, load_ctx.call)
      File.write(port_file, port.to_s)
      exit!(cluster.run)
    end

    wait_for_file(@state, "READY=1")
    port = File.read(port_file).to_i

    # Verify initial cert v1.test and worker-labeled metrics
    cctx = OpenSSL::SSL::SSLContext.new
    cctx.verify_mode = OpenSSL::SSL::VERIFY_NONE
    cctx.alpn_protocols = ["h2"]
    fetch_cert_and_metrics = lambda do
      raw = TCPSocket.new("127.0.0.1", port)
      ssl = OpenSSL::SSL::SSLSocket.new(raw, cctx)
      ssl.sync_close = true
      ssl.connect
      subject = ssl.peer_cert.subject.to_s
      client = Tana::Client.new(ssl)
      client.start
      prom = client.request("GET", "/metrics").body
      jbody = client.request("GET", "/metrics", [["accept", "application/json"]]).body
      client.close
      [subject, prom, JSON.parse(jbody)]
    end

    subj1, prom1, json1 = fetch_cert_and_metrics.call
    assert_includes subj1, "CN=v1.test"
    assert_includes prom1, "tana_worker_info{worker=\"0\",pid=\""
    assert_equal 0, json1["worker"]
    assert_operator json1["pid"], :>, 0

    # Swap certs on disk and send SIGHUP to cluster supervisor
    File.write(cert_path, c2_pem)
    File.write(key_path, k2_pem)
    Process.kill("HUP", pid)

    subj2 = nil
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 5.0
    while Process.clock_gettime(Process::CLOCK_MONOTONIC) < deadline
      subj2, = fetch_cert_and_metrics.call
      break if subj2.include?("CN=v2.test")

      sleep(0.05)
    end
    assert_includes subj2, "CN=v2.test"

    # Send SIGTTIN and verify both supervisor and worker thread dumps arrive
    Process.kill("TTIN", pid)
    dumped = wait_for_file(dump_file, "worker 0 thread dump", 5.0)
    assert_includes dumped, "tana: thread dump"
    assert_includes dumped, "worker 0 thread dump"
  ensure
    if pid
      Process.kill("TERM", pid) rescue nil
      Process.wait(pid) rescue nil
    end
  end

  def test_cluster_sigusr2_reexecs_preserving_listen_fds
    script = File.join(@dir, "reexec_server.rb")
    pid_log = File.join(@dir, "supervisors.log")
    drain_log = File.join(@dir, "drain.log")
    File.write(script, <<~RUBY)
      $LOAD_PATH.unshift(#{File.expand_path("../../lib", __dir__).inspect})
      require "tana/server/cluster"
      require "tana/server/socket_activation"

      module RecordHandoff
        def stop_accepting
          super
          File.write(#{drain_log.inspect}, "stop_accepting\\n", mode: "a")
        end

        def drain
          File.write(#{drain_log.inspect}, "drain\\n", mode: "a")
          super
        end
      end
      Tana::Server.prepend(RecordHandoff)

      File.write(#{pid_log.inspect}, "\#{Process.pid}\\n", mode: "a")
      config = Tana::Server::Config.new
      config.goaway_delay = 0.0
      config.drain_timeout = 1.0
      app = ->(_req, res) { res.deliver("pid=\#{Process.pid}") }
      cluster = Tana::Server::Cluster.new(
        workers: 1,
        app: app,
        config: config,
        http1: true,
        notify_file: #{@state.inspect},
        reexec_argv: [#{RbConfig.ruby.inspect}, #{script.inspect}],
      )
      fds = Tana::Server::SocketActivation.fds(ENV)
      if fds.empty?
        cluster.listen_unix(#{@socket.inspect})
      else
        fds.each { |fd| cluster.listen_fd(fd) }
      end
      result = cluster.run
      File.write(File.join(#{@dir.inspect}, "stopped-\#{Process.pid}"), "")
      exit!(result)
    RUBY

    pid1 = Process.spawn(RbConfig.ruby, script)
    wait_for_file(@state, "READY=1")

    # Confirm initial request works
    s1 = UNIXSocket.new(@socket)
    s1.write("GET / HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n")
    body1 = s1.read.split("\r\n\r\n", 2)[1]
    s1.close
    assert body1.start_with?("pid=")

    # Send SIGUSR2 to trigger zero-downtime re-exec with inherited FD
    Process.kill("USR2", pid1)
    Process.wait(pid1)

    pids = wait_for_file(pid_log, nil, 5.0).lines.map(&:to_i)
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 5.0
    while pids.length < 2 && Process.clock_gettime(Process::CLOCK_MONOTONIC) < deadline
      sleep(0.05)
      pids = File.read(pid_log).lines.map(&:to_i)
    end
    assert_operator pids.length, :>=, 2
    pid2 = pids[1]
    refute_equal pid1, pid2
    assert_equal %w[stop_accepting drain], File.readlines(drain_log, chomp: true)

    # Wait briefly for new supervisor's worker to serve on the inherited UNIX socket
    body2 = nil
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 5.0
    while Process.clock_gettime(Process::CLOCK_MONOTONIC) < deadline
      begin
        s2 = UNIXSocket.new(@socket)
        s2.write("GET / HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n")
        raw = s2.read
        s2.close
        body2 = raw.split("\r\n\r\n", 2)[1]
        break if body2 && body2.start_with?("pid=") && body2 != body1
      rescue SystemCallError, EOFError
        nil
      end
      sleep(0.05)
    end
    refute_nil body2
    refute_equal body1, body2
    Process.kill("TERM", pid2)
    wait_for_file(drain_log, /drain\ndrain\n/)
    assert_equal %w[stop_accepting drain drain], File.readlines(drain_log, chomp: true)
  ensure
    if File.exist?(pid_log)
      File.read(pid_log).lines.map(&:to_i).uniq.each do |p|
        Process.kill("TERM", p) rescue nil
      end
    end
    Process.wait(pid1) rescue nil
    if pid2
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 5
      sleep 0.02 until File.exist?(File.join(@dir, "stopped-#{pid2}")) || Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline
    end
  end

  def group_alive?(pgid)
    Process.kill(0, -pgid)
    true
  rescue Errno::ESRCH, Errno::EPERM
    false
  end

  def with_cli_cluster(*options)
    file = File.join(@dir, "app.rb")
    config = File.join(@dir, "config.rb")
    log = File.join(@dir, "stderr")
    File.write(file, 'Tana.app = ->(_req, res) { res.deliver("live") }')
    File.write(config, <<~RUBY)
      Tana.config.goaway_delay = 0.0
      Tana.config.drain_timeout = 1.0
      Tana.config.max_threads = 4
      Tana.config.after_fork = ->(_slot) { Tana.config.max_threads = 7 }
    RUBY
    pid = Process.spawn(
      RbConfig.ruby, "-I", File.expand_path("../../lib", __dir__),
      File.expand_path("../../exe/tana", __dir__), "serve", file,
      "--workers", "2", "--config", config, "--notify-file", @state,
      "--metrics-path", "/metrics", *options,
      pgroup: true, err: log, out: File.join(@dir, "stdout"),
    )
    wait_for_file(@state, "READY=1")
    yield pid, config, log
  ensure
    if pid
      begin
        Process.kill("TERM", -pid)
      rescue Errno::ESRCH, Errno::EPERM
        nil
      end
      begin
        Process.wait(pid)
      rescue Errno::ECHILD
        nil
      end
      # A replacement supervisor removes its sockets from @dir as it stops.
      wait_until { !group_alive?(pid) }
    end
  end

  def cli_metrics
    client = Tana::Client.unix(@socket)
    client.start
    response = client.request("GET", "/metrics", [["accept", "application/json"]])
    assert_equal 200, response.status
    JSON.parse(response.body)
  ensure
    client&.close
  end

  def test_cli_worker_slot_survives_app_loading
    with_cli_cluster("--unix", @socket) do
      metrics = cli_metrics
      assert_includes [0, 1], metrics["worker"]
      assert_operator metrics["pid"], :>, 0
    end
  end

  def test_cli_preloaded_server_uses_after_fork_config
    with_cli_cluster("--unix", @socket, "--preload") do
      assert_equal 7, cli_metrics["max_threads"]
    end
  end

  def test_cli_preloaded_workers_write_access_log
    with_cli_cluster("--unix", @socket, "--preload", "--access-log") do
      client = Tana::Client.unix(@socket)
      client.start
      assert_equal "live", client.request("GET", "/logged").body
    ensure
      client&.close
    end
    assert_includes File.read(File.join(@dir, "stdout")), "GET /logged status=200"
  end

  def test_replacement_workers_release_supervisor_descriptors
    control = File.join(@dir, "ctl.sock")
    seen = File.join(@dir, "inherited")
    with_cli_cluster("--unix", @socket, "--control-unix", control) do |pid|
      File.open(File.join(@dir, "app.rb"), "a") do |file|
        file.puts
        file.puts <<~RUBY
          Tana.config.after_fork = lambda do |_slot|
            sockets = ObjectSpace.each_object(UNIXSocket).count do |io|
              !io.closed? && io.local_address.unix_path == #{control.inspect}
            end
            File.open(#{seen.inspect}, "a") do |log|
              log.puts [sockets, ENV.key?("TANA_REEXEC_READY_FD")].join(" ")
            end
          end
        RUBY
      end
      client = UNIXSocket.new(control)
      client.write("stat")
      Process.kill("USR1", pid)
      wait_for_file(seen, /.*\n.*\n/)
      client.write("us\n")
      assert JSON.parse(client.gets)["ok"]
      Process.kill("USR2", pid)
      wait_for_file(@state, /READY=1.*READY=1/m)
      refute_includes File.read(@state), "STOPPING=1"
      assert_equal ["0 false"] * 4, File.readlines(seen, chomp: true)
    ensure
      client&.close
    end
  end

  def test_failed_reexec_keeps_serving
    with_cli_cluster("--unix", @socket) do |pid, config, log|
      File.write(config, 'raise ArgumentError, "replacement failed to boot"')
      Process.kill("USR2", pid)
      wait_for_file(log, "replacement failed to boot")
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 1.0
      while Process.clock_gettime(Process::CLOCK_MONOTONIC) < deadline
        break if File.read(@state).include?("STOPPING=1")
        sleep(0.05)
      end
      refute_includes File.read(@state), "STOPPING=1"
      client = Tana::Client.unix(@socket)
      client.start
      assert_equal "live", client.request("GET", "/").body
    ensure
      client&.close
    end
  end

  def test_cli_reexec_preserves_redirect_listener
    cert, key = make_cert_pair("example.test")
    cert_path = File.join(@dir, "cert.pem")
    key_path = File.join(@dir, "key.pem")
    File.write(cert_path, cert)
    File.write(key_path, key)
    port = TCPServer.open("127.0.0.1", 0) { |socket| socket.local_address.ip_port }
    with_cli_cluster(
      "--port", "0", "--tls-cert", cert_path, "--tls-key", key_path,
      "--redirect-http", port.to_s,
    ) do |pid, _config, log|
      Process.kill("USR2", pid)
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 5.0
      until File.read(@state).scan("READY=1").size == 2
        break if File.read(log).include?("EADDRINUSE") || Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline

        sleep(0.02)
      end
      assert_equal 2, File.read(@state).scan("READY=1").size, File.read(log)
      TCPSocket.open("127.0.0.1", port) do |socket|
        socket.timeout = 2.0
        socket.write("GET / HTTP/1.1\r\nHost: example.test\r\n\r\n")
        assert_includes socket.gets, "308"
      end
    end
  end

  def test_failed_worker_boot_reexec_preserves_pidfile_and_control_socket
    pidfile = File.join(@dir, "tana.pid")
    ctl_sock = File.join(@dir, "ctl.sock")
    app_file = File.join(@dir, "app.rb")
    with_cli_cluster("--unix", @socket, "--pidfile", pidfile, "--control-unix", ctl_sock) do |pid, _config, log|
      orig_pid = File.read(pidfile).strip.to_i
      assert_operator orig_pid, :>, 0
      st1 = JSON.parse(Tana::Server::Control.send_command(ctl_sock, "status"))
      assert_equal orig_pid, st1["pid"]

      # Break app so workers fail during boot (after supervisor config load!).
      File.write(app_file, 'raise RuntimeError, "worker boot boom"')
      Process.kill("USR2", pid)
      wait_for_file(log, "keeping current cluster")

      # Original supervisor must still own pidfile, control socket, and serve traffic.
      assert File.exist?(pidfile)
      assert_equal orig_pid, File.read(pidfile).strip.to_i
      st2 = JSON.parse(Tana::Server::Control.send_command(ctl_sock, "status"))
      assert_equal true, st2["ok"]
      assert_equal orig_pid, st2["pid"]

      client = Tana::Client.unix(@socket)
      client.start
      assert_equal "live", client.request("GET", "/").body
    ensure
      client&.close
    end
  end

  def test_successful_reexec_hands_off_pidfile_and_control_socket
    pidfile = File.join(@dir, "tana.pid")
    ctl_sock = File.join(@dir, "ctl.sock")
    with_cli_cluster("--unix", @socket, "--pidfile", pidfile, "--control-unix", ctl_sock) do |pid, _config, log|
      orig_pid = File.read(pidfile).strip.to_i
      Process.kill("USR2", pid)
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 5.0
      until File.read(@state).scan("READY=1").size == 2
        break if Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline

        sleep(0.02)
      end
      assert_equal 2, File.read(@state).scan("READY=1").size, File.read(log)

      # Wait for original supervisor process to exit cleanly.
      Process.wait(pid)
      new_pid = File.read(pidfile).strip.to_i
      refute_equal orig_pid, new_pid
      st = JSON.parse(Tana::Server::Control.send_command(ctl_sock, "status"))
      assert_equal true, st["ok"]
      assert_equal new_pid, st["pid"]
    ensure
      if File.exist?(pidfile)
        new_p = File.read(pidfile).strip.to_i
        Process.kill("TERM", new_p) rescue nil if new_p > 0 && new_p != pid
      end
    end
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 5.0
    paths = [@socket, ctl_sock, pidfile]
    sleep(0.02) while paths.any? { |path| File.exist?(path) } && Process.clock_gettime(Process::CLOCK_MONOTONIC) < deadline
    paths.each { |path| refute_path_exists path }
  end
end
