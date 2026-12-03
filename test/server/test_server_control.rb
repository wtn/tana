require "test_helper"
require "json"
require "stringio"
require "tmpdir"
require "fileutils"
require "tana/client"
require "tana/server"
require "tana/server/lifecycle"
require "tana/server/control"
require "tana/cli/command"

class TestServerControl < Minitest::Test
  def setup
    @dir = Dir.mktmpdir("tana-control")
    @ctl_sock = File.join(@dir, "control.sock")
  end

  def teardown
    FileUtils.remove_entry(@dir) if @dir && Dir.exist?(@dir)
  end

  def test_control_socket_status_stats_reload_threads_and_stop
    config = Tana::Server::Config.new
    config.goaway_delay = 0.0
    config.drain_timeout = 1.0
    app = ->(_req, res) { res.deliver("ok") }
    server = Tana::Server.new(app, config)
    port = server.listen_tcp("127.0.0.1", 0)

    reloaded = 0
    dump_io = StringIO.new
    lifecycle = Tana::Server::Lifecycle.new(
      server,
      on_reload: -> { reloaded += 1 },
      dump_io: dump_io,
    )
    control = Tana::Server::Control.new(
      @ctl_sock,
      server: server,
      lifecycle: lifecycle,
    )

    runner = Thread.new { lifecycle.run(trap: false) }
    control.start
    begin
      # Socket permissions should be 0600
      assert_equal 0o600, File.stat(@ctl_sock).mode & 0o777

      # Wait for server to accept a request
      client = nil
      50.times do
        begin
          client = Tana::Client.tcp("127.0.0.1", port)
          client.start
          break
        rescue SystemCallError, EOFError
          sleep(0.02)
        end
      end
      assert_equal "ok", client.request("GET", "/").body
      client.close

      # status
      status_res = JSON.parse(Tana::Server::Control.send_command(@ctl_sock, "status"))
      assert_equal true, status_res["ok"]
      assert_equal true, status_res["healthy"]
      assert_equal Process.pid, status_res["pid"]

      # stats
      stats_res = JSON.parse(Tana::Server::Control.send_command(@ctl_sock, "stats"))
      assert_equal true, stats_res["ok"]
      assert_equal 1, stats_res["stats"]["requests_total"]

      # reload
      reload_res = JSON.parse(Tana::Server::Control.send_command(@ctl_sock, "reload"))
      assert_equal true, reload_res["ok"]
      50.times { break if reloaded >= 1; sleep(0.02) }
      assert_equal 1, reloaded

      # threads
      threads_res = JSON.parse(Tana::Server::Control.send_command(@ctl_sock, "threads"))
      assert_equal true, threads_res["ok"]
      50.times { break if dump_io.string.include?("tana: thread dump"); sleep(0.02) }
      assert_includes dump_io.string, "tana: thread dump"

      # unknown command returns ok: false
      bad_res = JSON.parse(Tana::Server::Control.send_command(@ctl_sock, "bogus"))
      assert_equal false, bad_res["ok"]

      # stop via control socket ends lifecycle cleanly
      stop_res = JSON.parse(Tana::Server::Control.send_command(@ctl_sock, "stop"))
      assert_equal true, stop_res["ok"]
      assert runner.join(3.0), "expected lifecycle to exit after stop command"
    ensure
      control.stop
      lifecycle.stop
      runner.join(2.0)
    end

    refute File.exist?(@ctl_sock)
  end

  def test_cli_ctl_command_validates_args
    assert_equal 2, Tana::CLI::Command.ctl({})
    assert_equal 2, Tana::CLI::Command.ctl({ "--unix" => @ctl_sock }, "invalid_cmd")
  end

  def test_stopping_old_control_preserves_replacement
    old = Tana::Server::Control.new(@ctl_sock)
    replacement = Tana::Server::Control.new(@ctl_sock)
    old.start
    replacement.start(replace: true)
    old.stop

    assert File.socket?(@ctl_sock), "old control removed the replacement socket"
    assert JSON.parse(Tana::Server::Control.send_command(@ctl_sock, "status"))["ok"]
  ensure
    replacement&.stop
    old&.stop
  end

  def test_second_control_cannot_steal_live_socket
    first = Tana::Server::Control.new(@ctl_sock)
    second = Tana::Server::Control.new(@ctl_sock)
    first.start
    assert_raises(Errno::EADDRINUSE) { second.start }
    assert JSON.parse(Tana::Server::Control.send_command(@ctl_sock, "status"))["ok"]
  ensure
    second&.stop
    first&.stop
  end
end
