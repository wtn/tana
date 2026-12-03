require "test_helper"
require "support/expected_stderr"
require "support/cluster_helper"
require "io/nonblock"
require "json"
require "rbconfig"
require "socket"
require "stringio"
require "tmpdir"
require "tana/client"
require "tana/server/cluster"

class TestServerCluster < Minitest::Test
  include TanaTest
  include WorkerDiagnostics
  include ClusterTest

  def setup
    @dir = Dir.mktmpdir("tana-cluster")
    @socket = File.join(@dir, "cluster.sock")
    @state = File.join(@dir, "state")
  end

  def teardown
    FileUtils.remove_entry(@dir) if @dir && Dir.exist?(@dir)
  end

  def wait_for_file(path, timeout = 10.0)
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + timeout
    sleep(0.02) until File.exist?(path) && !File.read(path).empty? || Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
    assert File.exist?(path), "timed out waiting for #{path}"
  end

  def collect_pids(socket_path, count = 24)
    seen = {}
    count.times do
      body = fetch_h1(socket_path)
      seen[body.to_i] = true if body && !body.empty?
    end
    seen.keys.sort
  end

  def test_shared_listener_is_nonblocking_before_fork
    TCPServer.open("127.0.0.1", 0) do |listener|
      listener.nonblock = false
      cluster = Tana::Server::Cluster.new(
        workers: 2,
        app: ->(*) {},
        before_fork: -> { cluster.stop },
      )
      inherited = listener.dup
      inherited.autoclose = false
      cluster.listen_fd(inherited.fileno)
      cluster.run(trap: false)
      assert listener.nonblock?
    end
  end

  def test_repeated_crashes_back_off
    boots = File.join(@dir, "boots")
    hook = lambda do |_slot|
      File.write(boots, "#{Process.clock_gettime(Process::CLOCK_MONOTONIC)}\n", mode: "a")
      Thread.new do
        sleep(0.1)
        exit!(1)
      end
    end
    pid = fork do
      cluster = Tana::Server::Cluster.new(workers: 1, app: ->(*) {}, after_fork: hook, respawn_delay: 0.1)
      exit!(cluster.run)
    end
    wait_for_file(boots)
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 5
    sleep(0.02) until File.readlines(boots).length >= 4 || Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
    times = File.readlines(boots).map(&:to_f)
    assert_operator times.length, :>=, 4
    assert_operator times[3] - times[2], :>=, 0.48
  ensure
    Process.kill("TERM", pid)
    Process.wait(pid)
  end

  def test_workers_release_listeners_after_supervisor_death
    reader, writer = IO.pipe
    pid = fork do
      Process.setpgrp
      # The supervisor cannot remove its metrics directory after SIGKILL.
      ENV["TMPDIR"] = @dir
      reader.close
      cluster = Tana::Server::Cluster.new(workers: 2, app: ->(*) {}, notify_file: @state)
      cluster.listen_unix(@socket)
      exit!(cluster.run)
    end
    writer.close
    wait_for_file(@state)
    Process.kill("KILL", pid)
    Process.wait(pid)
    assert reader.wait_readable(3), "workers kept the pipe open after the supervisor exited"
    assert_nil reader.read_nonblock(1, exception: false)
    assert_raises(Errno::ECONNREFUSED, Errno::ENOENT) { UNIXSocket.open(@socket, &:close) }
  ensure
    reader.close
    begin
      Process.kill("KILL", -pid)
    rescue Errno::ESRCH
      nil
    end
  end

  def test_watchdog_runs_between_reaps
    cluster = Tana::Server::Cluster.new(workers: 1, app: ->(*) {}, notify_file: @state, watchdog_usec: 100_000)
    thread = Thread.new { cluster.run(trap: false) }
    wait_for_file(@state)
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 0.9
    sleep(0.02) until File.read(@state).scan("WATCHDOG=1").length >= 2 || Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
    assert_operator File.read(@state).scan("WATCHDOG=1").length, :>=, 2
  ensure
    cluster&.stop
    thread&.join(5)
  end

  def test_cluster_threaded_workers_hooks_and_clean_shutdown
    hooks_file = File.join(@dir, "hooks")
    app = Class.new do
      def call(_request, response)
        response.deliver(Process.pid.to_s)
      end
    end.new

    config = Tana::Server::Config.new
    config.goaway_delay = 0.0
    config.drain_timeout = 2.0
    config.max_threads = 4
    cluster = Tana::Server::Cluster.new(
      workers: 2,
      app: app,
      config: config,
      http1: true,
      before_fork: -> { File.write(hooks_file, "before:#{Process.pid}\n", mode: "a") },
      after_fork: ->(slot) { File.write(hooks_file, "after:#{slot}:#{Process.pid}\n", mode: "a") },
      notify_file: @state,
    )
    cluster.listen_unix(@socket)
    thread = Thread.new { cluster.run(trap: false) }

    wait_for_file(@state)
    assert_equal ["READY=1"], File.readlines(@state, chomp: true)
    assert_equal 2, cluster.worker_pids.size

    # Verify HTTP/2 works on the shared UNIX socket
    client = Tana::Client.unix(@socket, timeout: 5.0)
    client.start
    begin
      r = client.request("GET", "/pid")
      assert_equal 200, r.status
      assert_includes cluster.worker_pids, r.body.to_i
    ensure
      client.close
    end

    # Verify HTTP/1.1 works and hits worker processes
    h1_pid = fetch_h1(@socket).to_i
    assert_includes cluster.worker_pids, h1_pid

    hooks = File.readlines(hooks_file, chomp: true)
    assert_equal 1, hooks.count { |l| l.start_with?("before:") }
    assert_equal [0, 1], hooks.select { |l| l.start_with?("after:") }.map { |l| l.split(":")[1].to_i }.sort

    cluster.stop
    assert thread.join(10.0), "cluster did not stop"
    assert_equal ["READY=1", "STOPPING=1"], File.readlines(@state, chomp: true)
    refute File.exist?(@socket), "supervisor should unlink UNIX socket on exit"
  end

  def test_cluster_reactor_respawns_crashed_worker
    app = Class.new do
      def call(_request, response)
        response.deliver(Process.pid.to_s)
      end
    end.new

    config = Tana::Server::Config.new
    config.goaway_delay = 0.0
    config.drain_timeout = 2.0
    cluster = Tana::Server::Cluster.new(
      workers: 2,
      app: app,
      config: config,
      reactor: true,
      notify_file: @state,
      respawn_delay: 0.05,
    )
    cluster.listen_unix(@socket)
    thread = Thread.new { cluster.run(trap: false) }

    wait_for_file(@state)
    original_pids = cluster.worker_pids.dup
    assert_equal 2, original_pids.size

    victim = original_pids.first
    Process.kill("KILL", victim)

    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 5.0
    sleep(0.05) until (cluster.worker_pids.size == 2 && !cluster.worker_pids.include?(victim)) || Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline

    new_pids = cluster.worker_pids
    assert_equal 2, new_pids.size
    refute_includes new_pids, victim
    assert_operator cluster.restarts, :>=, 1
    assert_includes new_pids, fetch_h1(@socket).to_i

    cluster.stop
    assert thread.join(10.0), "cluster did not stop"
  end

  def test_cli_cluster_rolling_restart_with_sigusr1
    root = File.expand_path("../..", __dir__)
    app_file = File.join(@dir, "app.rb")
    File.write(app_file, <<~RUBY)
      class PidApp
        def call(_request, response)
          response.deliver(Process.pid.to_s)
        end
      end
      Tana.app = PidApp.new
      Tana.config.goaway_delay = 0.0
      Tana.config.drain_timeout = 2.0
    RUBY
    log_file = File.join(@dir, "log")
    pid = Process.spawn(
      RbConfig.ruby, "-I", File.join(root, "lib"), File.join(root, "exe/tana"),
      "serve", app_file, "--unix", @socket, "--workers", "2", "--reactor", "--preload",
      "--notify-file", @state,
      out: [log_file, "a"], err: [:child, :out],
    )
    begin
      wait_for_file(@state)
      before_pids = collect_pids(@socket, 30)
      refute_empty before_pids

      Process.kill("USR1", pid)
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 10.0
      after_pids = []
      while Process.clock_gettime(Process::CLOCK_MONOTONIC) < deadline
        after_pids = collect_pids(@socket, 20)
        break if !after_pids.empty? && (after_pids & before_pids).empty?

        sleep(0.05)
      end

      assert_empty(after_pids & before_pids, "expected rolling restart to replace workers #{before_pids.inspect}, got #{after_pids.inspect}")
      refute_empty after_pids
    ensure
      Process.kill("TERM", pid)
      _, status = Process.wait2(pid)
      assert_equal 0, status.exitstatus
    end
    refute File.exist?(@socket)
  end

  def test_reaper_leaves_unrelated_child_to_its_owner
    cluster = Tana::Server::Cluster.new(workers: 1, app: ->(*) {})
    child = fork { exit!(23) }
    worker = fork { exit!(0) }
    cluster.instance_variable_get(:@workers)[worker] = 0
    cluster.instance_variable_get(:@slots)[0] = worker
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 2
    until cluster.worker_pids.empty? || Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline
      sleep(0.01)
      cluster.send(:reap_children)
    end
    assert_equal 1, cluster.restarts
    assert_equal 23, Process.wait2(child).last.exitstatus
  ensure
    cluster.instance_variable_get(:@sig_r).close
    cluster.instance_variable_get(:@sig_w).close
  end

  def test_cluster_replaces_worker_after_reactor_thread_exits
    app = lambda do |request, response|
      Thread.exit if request.path == "/exit"
      response.deliver(Process.pid.to_s)
    end
    cluster = Tana::Server::Cluster.new(
      workers: 1, app: app, reactor: true, notify_file: @state, respawn_delay: 0.05,
    )
    cluster.listen_unix(@socket)
    thread = Thread.new { cluster.run(trap: false) }
    wait_for_file(@state)
    original = cluster.worker_pids.first
    UNIXSocket.open(@socket) do |socket|
      socket.write("GET /exit HTTP/1.1\r\nHost: x\r\n\r\n")
      assert socket.wait_readable(2)
    end
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 4
    sleep(0.05) while cluster.worker_pids.first == original && Process.clock_gettime(Process::CLOCK_MONOTONIC) < deadline
    refute_includes cluster.worker_pids, original
    refute_equal original, fetch_h1(@socket).to_i
  ensure
    cluster.stop
    assert thread.join(10)
  end

  def test_cluster_watchdog_skips_ping_when_no_workers_are_healthy
    notify_path = File.join(@dir, "watchdog_notify.log")
    cluster = Tana::Server::Cluster.new(
      workers: 2,
      app: ->(_, res) { res.deliver("ok") },
      config: Tana::Server::Config.new,
      notify_file: notify_path,
    )
    cluster.instance_variable_set(:@watchdog_interval, 0.01)
    cluster.instance_variable_set(:@next_ping, 0.0)
    cluster.instance_variable_set(:@slots, [nil, nil])

    cluster.send(:watchdog_wait, 0.02)
    written = File.exist?(notify_path) ? File.read(notify_path) : ""
    refute_includes written, "WATCHDOG=1"

    cluster.instance_variable_set(:@slots, [123, nil])
    cluster.instance_variable_set(:@next_ping, 0.0)
    cluster.send(:watchdog_wait, 0.02)
    refute File.exist?(notify_path)
  ensure
    cluster.instance_variable_get(:@sig_r).close
    cluster.instance_variable_get(:@sig_w).close
  end

  def test_reexec_does_not_notify_stopping_1
    notify_path = File.join(@dir, "reexec_notify.log")
    cfg = Tana::Server::Config.new
    cfg.goaway_delay = 0.0
    cluster = Tana::Server::Cluster.new(
      workers: 1,
      app: ->(_, res) { res.deliver("ok") },
      config: cfg,
      notify_file: notify_path,
    )
    cluster.listen_tcp("127.0.0.1", 0)
    cluster.define_singleton_method(:perform_reexec) do
      @reexeced = true
      @stopping = true
    end
    cluster.reexec
    th = Thread.new { cluster.run(trap: false) }
    assert th.join(5.0), "cluster did not exit after reexec"
    notes = File.exist?(notify_path) ? File.read(notify_path) : ""
    refute_includes notes, "STOPPING=1", "old supervisor sent STOPPING=1 after SIGUSR2 re-exec, killing systemd cgroup"
  end

  def test_access_log_flag_preserves_json_format_in_cluster_mode
    log_in, log_out = IO.pipe
    cfg = Tana::Server::Config.new
    cfg.access_log = :json
    cfg.http1 = true
    cfg.goaway_delay = 0.0
    cluster = Tana::Server::Cluster.new(
      workers: 1,
      app: ->(_, res) { res.deliver("ok") },
      config: cfg,
      http1: true,
      access_log_io: log_out,
      after_fork: ->(_slot) { cfg.access_log = true },
    )
    port = cluster.listen_tcp("127.0.0.1", 0)
    ready = Queue.new
    cluster.instance_variable_set(:@on_ready, -> { ready << true })
    th = Thread.new { cluster.run(trap: false) }
    assert ready.pop(timeout: 3)
    TCPSocket.open("127.0.0.1", port) do |sock|
      sock.write("GET /json-check HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n")
      sock.read if sock.wait_readable(1.0)
    end
    assert log_in.wait_readable(2.0)
    assert_equal "/json-check", JSON.parse(log_in.gets).fetch("target")
  ensure
    log_in&.close
    log_out&.close
    cluster&.stop
    th&.join(3.0)
  end
end
