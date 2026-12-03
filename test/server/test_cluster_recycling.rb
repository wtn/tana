require "test_helper"
require "socket"
require "tmpdir"
require "fileutils"
require "tana/server/cluster"
require "tana/cli/command"

class TestClusterRecycling < Minitest::Test
  include TanaTest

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

  def fetch_h1(path)
    s = UNIXSocket.new(path)
    s.timeout = 5.0
    begin
      s.write("GET /pid HTTP/1.1\r\nHost: example.test\r\nConnection: close\r\n\r\n")
      raw = s.read
      _, body = raw.split("\r\n\r\n", 2)
      body
    ensure
      s.close
    end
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
end
