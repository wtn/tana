require "test_helper"
require "socket"
require "tmpdir"
require "tana/client"
require "tana/server"
require "tana/server/reactor"
require "tana/server/tls"
require "tana/server/socket_activation"
require "tana/cli/command"

class TestServerSocketActivation < Minitest::Test
  def test_socket_activation_fds_parses_env
    pid = Process.pid.to_s
    assert_equal [], Tana::Server::SocketActivation.fds({})
    assert_equal [], Tana::Server::SocketActivation.fds({ "LISTEN_PID" => pid, "LISTEN_FDS" => "0" })
    assert_equal [], Tana::Server::SocketActivation.fds({ "LISTEN_PID" => "99999999", "LISTEN_FDS" => "2" })
    assert_equal [3], Tana::Server::SocketActivation.fds({ "LISTEN_PID" => pid, "LISTEN_FDS" => "1" })
    assert_equal [3, 4, 5], Tana::Server::SocketActivation.fds({ "LISTEN_PID" => pid, "LISTEN_FDS" => "3" })
  end

  def test_server_listen_fd_tcp_and_unix
    parent_tcp = TCPServer.new("127.0.0.1", 0)
    port = parent_tcp.local_address.ip_port
    dup_tcp = parent_tcp.dup

    Dir.mktmpdir do |dir|
      unix_path = File.join(dir, "activated.sock")
      parent_unix = UNIXServer.new(unix_path)
      dup_unix = parent_unix.dup

      app = lambda do |request, response|
        response.write("fd:#{request.path}")
        response.finish
      end
      server = Tana::Server.new(app)
      assert_equal port, server.listen_fd(dup_tcp.fileno)
      dup_tcp.autoclose = false
      assert_equal 0, server.listen_fd(dup_unix.fileno)
      dup_unix.autoclose = false
      server.start

      begin
        client = Tana::Client.tcp("127.0.0.1", port)
        client.start
        response = client.request("GET", "/tcp")
        assert_equal 200, response.status
        assert_equal "fd:/tcp", response.body
        client.close

        uclient = Tana::Client.unix(unix_path)
        uclient.start
        uresp = uclient.request("GET", "/unix")
        assert_equal 200, uresp.status
        assert_equal "fd:/unix", uresp.body
        uclient.close
      ensure
        server.stop
      end

      # External unix socket file must NOT be unlinked when server stops.
      assert File.socket?(unix_path)
      parent_unix.close
    end
  ensure
    parent_tcp&.close
  end

  def test_reactor_listen_fd_serves_http2
    parent_tcp = TCPServer.new("127.0.0.1", 0)
    port = parent_tcp.local_address.ip_port
    dup_tcp = parent_tcp.dup

    app = lambda do |request, response|
      response.write("reactor-fd:#{request.path}")
      response.finish
    end
    reactor = Tana::Server::Reactor.new(app)
    assert_equal port, reactor.listen_fd(dup_tcp.fileno)
    dup_tcp.autoclose = false
    reactor.start

    begin
      client = Tana::Client.tcp("127.0.0.1", port)
      client.start
      response = client.request("GET", "/ok")
      assert_equal 200, response.status
      assert_equal "reactor-fd:/ok", response.body
      client.close
    ensure
      reactor.stop
    end
  ensure
    parent_tcp&.close
  end

  def test_reuse_port_allows_two_listeners_on_same_port
    skip "SO_REUSEPORT not defined" unless defined?(Socket::SO_REUSEPORT)

    app = lambda do |_request, response|
      response.write("reused")
      response.finish
    end
    s1 = Tana::Server.new(app)
    s2 = Tana::Server::Reactor.new(app)
    port = s1.listen_tcp_reuse_port("127.0.0.1", 0)
    port2 = s2.listen_tcp("127.0.0.1", port, reuse_port: true)
    assert_equal port, port2

    s1.start
    s2.start
    begin
      client = Tana::Client.tcp("127.0.0.1", port)
      client.start
      response = client.request("GET", "/")
      assert_equal 200, response.status
      assert_equal "reused", response.body
      client.close
    ensure
      s1.stop
      s2.stop
    end
  end

  def test_cli_parses_fd_listener_and_reuse_port_and_listen_fds_env
    opts = Tana::CLI::Command.parse(["--listen", "fd://3", "--reuse-port"])
    assert_equal "true", opts["--reuse-port"]
    listeners = Tana::CLI::Command.listeners(opts)
    assert_equal [["fd", "3", ""]], listeners

    pid = Process.pid.to_s
    env_listeners = Tana::CLI::Command.listeners({}, { "LISTEN_PID" => pid, "LISTEN_FDS" => "2" })
    assert_equal [["fd", "3", ""], ["fd", "4", ""]], env_listeners
  end

  def test_inherited_unix_socket_is_unlinked_at_stop
    Dir.mktmpdir("tana-handoff") do |dir|
      path = File.join(dir, "handoff.sock")
      raw = Tana::Server::Listener.bind_unix(path)
      dup = raw.dup
      dup.autoclose = false
      fd = dup.fileno
      raw.close

      config = Tana::Server::Config.new
      config.goaway_delay = 0.0
      server = Tana::Server.new(->(_, res) { res.deliver("ok") }, config)
      server.listen_fd(fd, unlink: true)
      server.start
      server.stop(1.0)
      refute File.exist?(path), "inherited UNIX socket path was left behind after stop"
    end
  end
end
