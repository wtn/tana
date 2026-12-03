require "test_helper"
require "support/expected_stderr"
require "support/cluster_helper"
require "socket"
require "tmpdir"
require "fileutils"
require "tana/server/cluster"
require "tana/cli/command"

class TestClusterRecycling < Minitest::Test
  include TanaTest
  include WorkerDiagnostics
  include ClusterTest

  def setup
    @dir = Dir.mktmpdir("tana-recycle")
    @socket = File.join(@dir, "cluster.sock")
    @state = File.join(@dir, "state")
  end

  def teardown
    FileUtils.remove_entry(@dir) if @dir && Dir.exist?(@dir)
  end

  def wait_for_file(path, timeout = 10.0)
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + timeout
    sleep(0.02) until (File.exist?(path) && !File.read(path).empty?) || Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
    assert File.exist?(path), "timed out waiting for #{path}"
  end

  def test_worker_recycles_after_max_requests
    pid = fork do
      config = Tana::Server::Config.new
      config.goaway_delay = 0.0
      config.drain_timeout = 1.0
      config.worker_max_requests = 3
      app = lambda do |_request, response|
        response.deliver(Process.pid.to_s)
      end
      cluster = Tana::Server::Cluster.new(
        workers: 1,
        app: app,
        config: config,
        http1: true,
        notify_file: @state,
        respawn_delay: 0.05,
      )
      cluster.listen_unix(@socket)
      exit!(cluster.run)
    end

    wait_for_file(@state)

    first_pid = fetch_h1(@socket).to_i
    assert_operator first_pid, :>, 0
    assert_equal first_pid, fetch_h1(@socket).to_i
    assert_equal first_pid, fetch_h1(@socket).to_i

    # After 3 requests, worker should drain, exit 0, and supervisor respawns a fresh PID.
    new_pid = nil
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 8.0
    while Process.clock_gettime(Process::CLOCK_MONOTONIC) < deadline
      begin
        got = fetch_h1(@socket).to_i
        if got > 0 && got != first_pid
          new_pid = got
          break
        end
      rescue SystemCallError, EOFError, NoMethodError
        nil
      end
      sleep(0.05)
    end

    refute_nil new_pid, "expected worker to recycle to a new PID after worker_max_requests"
    refute_equal first_pid, new_pid
  ensure
    if pid
      Process.kill("TERM", pid) rescue nil
      Process.wait(pid) rescue nil
    end
  end

  def test_worker_recycles_after_max_rss_mb
    rss_flag = File.join(@dir, "high_rss")
    pid = fork do
      config = Tana::Server::Config.new
      config.goaway_delay = 0.0
      config.drain_timeout = 1.0
      config.worker_max_rss_mb = 100
      app = lambda do |_request, response|
        response.deliver(Process.pid.to_s)
      end
      reader = lambda do
        File.exist?(rss_flag) ? 250.0 : 20.0
      end
      cluster = Tana::Server::Cluster.new(
        workers: 1,
        app: app,
        config: config,
        http1: true,
        notify_file: @state,
        respawn_delay: 0.05,
        rss_reader: reader,
      )
      cluster.listen_unix(@socket)
      exit!(cluster.run)
    end

    wait_for_file(@state)

    first_pid = fetch_h1(@socket).to_i
    assert_operator first_pid, :>, 0

    # Trigger simulated high RSS -> worker should recycle once, then clear flag so new worker stays alive.
    File.write(rss_flag, "1")
    new_pid = nil
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 8.0
    while Process.clock_gettime(Process::CLOCK_MONOTONIC) < deadline
      begin
        got = fetch_h1(@socket).to_i
        if got > 0 && got != first_pid
          new_pid = got
          File.unlink(rss_flag) if File.exist?(rss_flag)
          break
        end
      rescue SystemCallError, EOFError, NoMethodError
        nil
      end
      sleep(0.05)
    end

    refute_nil new_pid, "expected worker to recycle to a new PID after worker_max_rss_mb"
    refute_equal first_pid, new_pid
  ensure
    if pid
      Process.kill("TERM", pid) rescue nil
      Process.wait(pid) rescue nil
    end
  end

  def test_rss_mb_returns_positive_number
    rss = Tana::Server::Cluster.rss_mb
    assert_kind_of Float, rss
    assert_operator rss, :>, 0.0
  end

  def test_cli_parses_worker_recycling_options
    opts = Tana::CLI::Command.parse(["--worker-max-requests", "5000", "--worker-max-rss-mb", "512"])
    config = Tana::CLI::Command.configure_app(Tana::Server::Config.new, opts, nil)
    assert_equal 5000, config.worker_max_requests
    assert_equal 512, config.worker_max_rss_mb
  end

  def expected_stderr?(line)
    return true if name == "test_recycling_keeps_worker_online_when_replacement_fails_to_boot" && line.start_with?("tana: worker")

    super
  end

  def test_recycling_keeps_worker_online_when_replacement_fails_to_boot
    flag = File.join(@dir, "fail_next")
    loader = lambda do
      raise "transient boot failure" if File.exist?(flag)

      cfg = Tana::Server::Config.new
      cfg.http1 = true
      cfg.goaway_delay = 0.0
      [->(_req, res) { res.deliver("ok") }, cfg]
    end
    base_cfg = Tana::Server::Config.new
    base_cfg.goaway_delay = 0.0
    cluster = Tana::Server::Cluster.new(
      workers: 1,
      app_loader: loader,
      config: base_cfg,
      http1: true,
      preload: false,
      max_requests: 1,
      ready_timeout: 0.05,
      respawn_delay: 0.05,
      watchdog_usec: 100_000,
    )
    port = cluster.listen_tcp("127.0.0.1", 0)
    ready = Queue.new
    cluster.instance_variable_set(:@on_ready, -> { ready << true })
    th = Thread.new { cluster.run(trap: false) }
    assert ready.pop(timeout: 3), "initial worker did not boot"
    File.write(flag, "1")

    TCPSocket.open("127.0.0.1", port) do |s1|
      s1.write("GET / HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n")
      reply1 = s1.wait_readable(1.0) ? s1.read : ""
      assert_includes reply1, "200 OK"
    end

    # Wait past @ready_timeout + 5.0 (5.05s): DEPLOY-RECYCLE requires old worker to stay online.
    sleep(5.25)
    reply =
      begin
        TCPSocket.open("127.0.0.1", port) do |s2|
          s2.write("GET /still-up HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n")
          s2.wait_readable(0.5) ? s2.read : ""
        end
      rescue SystemCallError, IOError
        ""
      end
    assert_includes reply, "200 OK", "recycled worker shut itself down after replacement failed to boot (0 live workers)"
  ensure
    cluster&.stop
    th&.join(3.0)
  end
end
