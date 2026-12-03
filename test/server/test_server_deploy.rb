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

  def test_redirect_rejects_fragments_and_invalid_authorities
    redirect = Tana::Server::Deploy::HTTPRedirect.new("127.0.0.1", 0)
    port = redirect.start
    [["/a#b", "example.com"], ["/", "bad?host"], ["/", "[::1]extra"], ["/", "example.com:99999"]].each do |target, host|
      TCPSocket.open("127.0.0.1", port) do |socket|
        socket.write("GET #{target} HTTP/1.1\r\nHost: #{host}\r\n\r\n")
        assert_includes socket.read, "HTTP/1.1 400"
      end
    end
  ensure
    redirect.stop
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
      # A close with the written bytes unread resets the connection.
      response = begin
        socket.read
      rescue Errno::ECONNRESET
        ""
      end
      assert_empty response unless response.start_with?("HTTP/1.1 4")
    end
  ensure
    redirect&.stop
  end

  def test_pidfile_replaces_a_symlink
    Dir.mktmpdir do |dir|
      target = File.join(dir, "target")
      path = File.join(dir, "tana.pid")
      File.write(target, "keep")
      File.symlink(target, path)
      Tana::Server::Deploy.write_pidfile(path)
      assert_equal "keep", File.read(target)
      assert_equal "#{Process.pid}\n", File.read(path)
    end
  end

  def test_http_redirect_limits_connections_per_address
    clients = []
    redirect = Tana::Server::Deploy::HTTPRedirect.new("127.0.0.1", 0, https_port: 8443, timeout: 5.0, max_connections: 4)
    port = redirect.start
    clients = Array.new(3) { TCPSocket.new("127.0.0.1", port) }
    assert clients.last.wait_readable(1.0), "third connection exceeded the address share"
    assert_nil clients.last.read_nonblock(1, exception: false)
    clients.first.write("GET / HTTP/1.1\r\nHost: example.test\r\n\r\n")
    reply = clients.first.wait_readable(1.0) ? clients.first.read : ""
    assert_includes reply, "308 Permanent Redirect"
  ensure
    clients.each { |c| c.close rescue nil }
    redirect&.stop
  end

  def safe_redirect_read(socket, timeout = 1.0)
    return "" unless socket.wait_readable(timeout)

    socket.read
  rescue Errno::ECONNRESET, EOFError, IOError
    ""
  end

  def test_http_redirect_rejects_bare_lf_host_smuggling_and_extra_request_line_spaces
    redirect = Tana::Server::Deploy::HTTPRedirect.new("127.0.0.1", 0, https_port: 443)
    port = redirect.start
    TCPSocket.open("127.0.0.1", port) do |s1|
      s1.write("GET /login HTTP/1.1\r\nX-Pad: 1\nHost: trusted.example.com\r\nHost: attacker.example\r\n\r\n")
      reply1 = safe_redirect_read(s1)
      assert_includes reply1, "400 Bad Request", "HTTPRedirect accepted bare-LF Host smuggling: #{reply1.inspect}"
    end
    TCPSocket.open("127.0.0.1", port) do |s2|
      s2.write("GET /login extra HTTP/1.1\r\nHost: trusted.example.com\r\n\r\n")
      reply2 = safe_redirect_read(s2)
      assert_includes reply2, "400 Bad Request", "HTTPRedirect accepted malformed 4-token request line"
    end
  ensure
    redirect&.stop
  end

  def test_http_redirect_delivers_308_for_post_with_body_exceeding_max_head
    redirect = Tana::Server::Deploy::HTTPRedirect.new("127.0.0.1", 0, https_port: 443)
    port = redirect.start
    TCPSocket.open("127.0.0.1", port) do |sock|
      payload = "POST /submit HTTP/1.1\r\nHost: example.com\r\nX-Pad: #{"a" * 4900}\r\nContent-Length: 4000\r\n\r\n#{"b" * 4000}"
      sock.write(payload)
      reply = safe_redirect_read(sock)
      assert_includes reply, "308 Permanent Redirect", "HTTPRedirect failed on 5KB header + 4KB POST body: #{reply.inspect}"
    end
  ensure
    redirect&.stop
  end

  def test_http_redirect_includes_date_header_on_308_400_and_408
    imf_date = /\r\ndate: [A-Z][a-z]{2}, \d{2} [A-Z][a-z]{2} \d{4} \d{2}:\d{2}:\d{2} GMT\r\n/i
    redirect = Tana::Server::Deploy::HTTPRedirect.new("127.0.0.1", 0, https_port: 443, timeout: 0.15)
    port = redirect.start

    TCPSocket.open("127.0.0.1", port) do |sock|
      sock.write("GET /ok HTTP/1.1\r\nHost: example.com\r\n\r\n")
      reply = safe_redirect_read(sock)
      assert_includes reply, "HTTP/1.1 308 Permanent Redirect\r\n"
      assert_match imf_date, reply
    end

    TCPSocket.open("127.0.0.1", port) do |sock|
      sock.write("GET /bad#frag HTTP/1.1\r\nHost: example.com\r\n\r\n")
      reply = safe_redirect_read(sock)
      assert_includes reply, "HTTP/1.1 400 Bad Request\r\n"
      assert_match imf_date, reply
    end

    TCPSocket.open("127.0.0.1", port) do |sock|
      sock.write("GET /slow HTTP/1.1\r\n")
      reply = safe_redirect_read(sock, 1.0)
      assert_includes reply, "HTTP/1.1 408 Request Timeout\r\n"
      assert_match imf_date, reply
    end
  ensure
    redirect&.stop
  end
end
