require "support/server_helper"
require "rbconfig"
require "tana/cli/health"
require "tana/server/descriptors"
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
    refute_nil @app.seen.pop(timeout: 5)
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
    wait_until { File.socket?(@path) }
    client.request("GET", "/")
    sleep 0.15

    assert_includes `ps -o command= -p #{Process.pid}`.strip, "tana: connections 1/1 requests 0/1"
    lifecycle.stop
    thread.join(5)
    Process.setproctitle(title)
    @server = nil
  end

  def test_health_limits_response_size_and_total_wait
    start_server(lambda do |request, response|
      if request.path == "/large"
        response.deliver("x" * 100_000)
      else
        10.times do
          response.write("x")
          sleep 0.03
        end
      end
    end)
    refute Tana::CLI::Health.check(@path, nil, 0, "/large", 2.0)
    refute Tana::CLI::Health.check(@path, nil, 0, "/slow", 0.15)
  end

  def test_health_check_and_the_tana_command
    build
    @server.start
    root = File.expand_path("../..", __dir__)
    tana = [RbConfig.ruby, "-I", File.join(root, "lib"), File.join(root, "exe/tana")]

    assert Tana::CLI::Health.check(@path, "", 0, "/up", 2.0)
    refute Tana::CLI::Health.check(@path, "", 0, "/raise", 2.0)
    refute Tana::CLI::Health.check(File.join(@dir, "absent.sock"), "", 0, "/up", 2.0)
    assert system(*tana, "health", "--h2c", "--unix", @path)
    refute system(*tana, "health", "--unix", @path, "--path", "/raise")
    refute system(*tana, "health", "--unix", File.join(@dir, "absent.sock"))
    refute system(*tana, "bogus", err: File::NULL)
    port = @server.listen_tcp("127.0.0.1", 0)
    @server.start
    assert system(*tana, "health", "--port", port.to_s, "--timeout", "2")
  end

  def test_notify_rescues_argument_error_on_overlong_notify_socket_path
    long_path = "/tmp/" + ("a" * 130) + ".sock"
    lifecycle = Tana::Server::Lifecycle.new(
      Tana::Server.new(->(_, res) { res.deliver("ok") }, Tana::Server::Config.new),
      notify_socket: long_path,
    )
    lifecycle.send(:notify, "READY=1")
    pass
  end

  def test_descriptors_fit_raises_soft_nofile_when_max_connections_is_zero
    raised_to = nil
    Process.singleton_class.class_eval do
      alias_method :orig_getrlimit_v010, :getrlimit
      alias_method :orig_setrlimit_v010, :setrlimit
      define_method(:getrlimit) { |_| [256, 4096] }
      define_method(:setrlimit) { |_, soft, _| raised_to = soft }
    end
    cfg = Tana::Server::Config.new
    cfg.max_connections = 0
    Tana::Server::Descriptors.fit(cfg)
    assert_equal 4096, raised_to, "Descriptors.fit left soft RLIMIT_NOFILE at 256 when max_connections = 0"
  ensure
    Process.singleton_class.class_eval do
      alias_method :getrlimit, :orig_getrlimit_v010
      alias_method :setrlimit, :orig_setrlimit_v010
      remove_method :orig_getrlimit_v010
      remove_method :orig_setrlimit_v010
    end
  end

  def test_lifecycle_without_tls_ignores_sighup_instead_of_terminating
    Dir.mktmpdir("tana-lc-hup") do |dir|
      notify_path = File.join(dir, "notify.log")
      pid = fork do
        $stdout.reopen(File::NULL, "w")
        $stderr.reopen(File::NULL, "w")
        cfg = Tana::Server::Config.new
        cfg.goaway_delay = 0.0
        srv = Tana::Server.new(->(_, res) { res.deliver("ok") }, cfg)
        srv.listen_tcp("127.0.0.1", 0)
        lc = Tana::Server::Lifecycle.new(srv, notify_file: notify_path)
        lc.run
        exit!(0)
      end
      wait_until { File.exist?(notify_path) && File.read(notify_path).include?("READY=1") }

      Process.kill("HUP", pid)
      sleep(0.1)
      _, dead = Process.waitpid2(pid, Process::WNOHANG)
      refute dead, "SIGHUP killed non-TLS Tana::Server::Lifecycle process immediately (#{dead.inspect})"
    ensure
      if pid
        begin
          Process.kill("TERM", pid)
          Process.waitpid2(pid)
        rescue Errno::ESRCH, Errno::ECHILD
          nil
        end
      end
    end
  end
end
