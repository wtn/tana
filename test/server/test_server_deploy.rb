require "test_helper"
require "socket"
require "tmpdir"
require "fileutils"
require "tana/server/deploy"
require "tana/cli/command"

class TestServerDeploy < Minitest::Test
  def test_pidfile_write_and_safe_remove
    Dir.mktmpdir do |dir|
      path = File.join(dir, "sub", "tana.pid")
      Tana::Server::Deploy.write_pidfile(path)
      assert_equal "#{Process.pid}\n", File.read(path)

      # Should NOT remove if another PID overwrote it.
      File.write(path, "99999999\n")
      Tana::Server::Deploy.remove_pidfile(path)
      assert File.exist?(path)

      # Should remove when PID matches.
      File.write(path, "#{Process.pid}\n")
      Tana::Server::Deploy.remove_pidfile(path)
      refute File.exist?(path)
    end
  end

  def test_http_redirect_308_standard_and_custom_https_port
    redirect = Tana::Server::Deploy::HTTPRedirect.new("127.0.0.1", 0, https_port: 443)
    port = redirect.start
    begin
      sock = TCPSocket.new("127.0.0.1", port)
      sock.write("GET /items?a=1 HTTP/1.1\r\nHost: example.com:80\r\nConnection: close\r\n\r\n")
      raw = sock.read
      sock.close
      assert_includes raw, "HTTP/1.1 308 Permanent Redirect\r\n"
      assert_includes raw, "location: https://example.com/items?a=1\r\n"
    ensure
      redirect.stop
    end

    redirect2 = Tana::Server::Deploy::HTTPRedirect.new("127.0.0.1", 0, https_port: 8443)
    port2 = redirect2.start
    begin
      sock = TCPSocket.new("127.0.0.1", port2)
      sock.write("GET /hello HTTP/1.1\r\nHost: [::1]:8080\r\n\r\n")
      raw = sock.read
      sock.close
      assert_includes raw, "HTTP/1.1 308 Permanent Redirect\r\n"
      assert_includes raw, "location: https://[::1]:8443/hello\r\n"
    ensure
      redirect2.stop
    end
  end

  def test_cli_env_fallbacks_port_web_concurrency_rails_max_threads
    listeners = Tana::CLI::Command.listeners({}, { "PORT" => "3000" })
    assert_equal [["127.0.0.1", "3000"]], listeners

    # Explicit --port overrides PORT env.
    listeners2 = Tana::CLI::Command.listeners({ "--port" => "4000" }, { "PORT" => "3000" })
    assert_equal [["127.0.0.1", "4000"]], listeners2

    config = Tana::CLI::Command.configure_app(
      Tana::Server::Config.new,
      {},
      nil,
      { "WEB_CONCURRENCY" => "3", "RAILS_MAX_THREADS" => "5" },
    )
    assert_equal 3, config.workers
    assert_equal 5, config.max_threads

    # Explicit CLI --threads overrides RAILS_MAX_THREADS.
    config2 = Tana::CLI::Command.configure_app(
      Tana::Server::Config.new,
      { "--threads" => "12" },
      nil,
      { "RAILS_MAX_THREADS" => "5" },
    )
    assert_equal 12, config2.max_threads
  end

  def test_redirect_deadline_covers_the_entire_head
    redirect = Tana::Server::Deploy::HTTPRedirect.new("127.0.0.1", 0, timeout: 0.3)
    port = redirect.start
    TCPSocket.open("127.0.0.1", port) do |socket|
      socket.write("GET / HTTP/1.1\r\nHost: example.test\r\nX-Value: ")
      12.times do
        break if socket.wait_readable(0.05)

        socket.write("x")
      end
      assert socket.wait_readable(0.05), "redirect still waiting after two header timeouts"
      socket.timeout = 1.0
      response = socket.read
      assert_empty response unless response.start_with?("HTTP/1.1 4")
    end
  ensure
    redirect&.stop
  end
end
