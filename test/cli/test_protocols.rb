require "open3"
require "test_helper"
require "support/tls_helper"
require "fileutils"
require "rbconfig"
require "socket"
require "tmpdir"
require "tana"
require "tana/cli/command"
require "tana/cli/health"
require "tana/cli/tune"
require "tana/client"
require "tana/server/http1"
require "tana/server/tls"

# Protocol selection in config.protocol, `tana health --h1`, and the
# configurations that `tana tune` writes.
class TestCLIProtocols < Minitest::Test
  include TanaTest
  include TLSTest

  ROOT = File.expand_path("../..", __dir__)

  APP = <<~RUBY.freeze
    class ProtocolApp
      def call(request, response)
        response.deliver("\#{request.http_version} \#{request.path}")
      end
    end
    Tana.app = ProtocolApp.new
    Tana.config.goaway_delay = 0.0
    Tana.config.drain_timeout = 2.0
    Tana.config.health_path = "/up"
  RUBY

  def setup
    @dir = Dir.mktmpdir("tana-protocol")
    @socket = File.join(@dir, "tana.sock")
  end

  def teardown
    FileUtils.remove_entry(@dir)
  end

  def tana(*arguments)
    [RbConfig.ruby, "-I", File.join(ROOT, "lib"), File.join(ROOT, "exe/tana"), *arguments]
  end

  # Starts `tana serve` with the app and the configuration file text,
  # and yields once the UNIX socket accepts connections.
  def serve(config_text, *flags)
    app = File.join(@dir, "app.rb")
    File.write(app, APP)
    config = File.join(@dir, "tana.rb")
    File.write(config, config_text)
    log = File.join(@dir, "log")
    FileUtils.rm_f(@socket)
    pid = Process.spawn(*tana("serve", app, "--unix", @socket, "--config", config, "--timeslice", "0", *flags), out: [log, "w"], err: [:child, :out])
    begin
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 15
      until Tana::CLI::Health.check(@socket, nil, 0, "/up", 1.0, http1: true) || Tana::CLI::Health.check(@socket, nil, 0, "/up", 1.0)
        flunk("tana serve did not start: #{File.read(log)}") if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline || Process.waitpid(pid, Process::WNOHANG)
        sleep 0.05
      end
      yield File.read(log)
    ensure
      Process.kill("TERM", pid)
      Process.wait(pid)
    end
  end

  # The answer to an HTTP/1.1 GET: "200 HTTP/1.1 /h1", "426", or
  # "closed".
  def http1_result
    reply = UNIXSocket.open(@socket) do |socket|
      socket.write("GET /h1 HTTP/1.1\r\nHost: example.test\r\nConnection: close\r\n\r\n")
      socket.read
    end
    return "closed" if reply.nil? || reply.empty?
    return "426" if reply.start_with?("HTTP/1.1 426 ")

    "#{reply[9, 3]} #{reply.split("\r\n\r\n", 2)[1]}"
  end

  # The answer to an HTTP/2 GET: "200 HTTP/2 /h2", or "closed".
  def http2_result
    client = Tana::Client.unix(@socket, timeout: 2.0)
    begin
      client.start
      response = client.request("GET", "/h2")
      response.complete ? "#{response.status} #{response.body}" : "closed"
    ensure
      client.close
    end
  rescue IOError, SystemCallError, Tana::Error
    "closed"
  end

  MODES = [
    Tana::CLI::Tune::Candidate.new("threaded", :threaded, 1, 4),
    Tana::CLI::Tune::Candidate.new("reactor", :reactor, 1, 0),
    Tana::CLI::Tune::Candidate.new("threaded(w=2)", :threaded, 2, 4),
    Tana::CLI::Tune::Candidate.new("reactor(w=2)", :reactor, 2, 0),
  ].freeze

  def test_tune_h1_configurations_serve_http1_only
    MODES.each do |candidate|
      snippet = Tana::CLI::Tune.config_snippet(candidate, http1: true)
      assert_includes snippet, "config.protocol = :h1"
      refute_includes snippet, "config.http1"

      serve(snippet) do |log|
        assert_includes log, "mode=#{candidate.mode}", candidate.label
        assert_equal "200 HTTP/1.1 /h1", http1_result, candidate.label
        assert_equal "closed", http2_result, candidate.label
        assert system(*tana("health", "--h1", "--unix", @socket)), candidate.label
      end
    end
  end

  # Without --h1 the snippet selects no protocol: the threaded server
  # keeps its HTTP/2 default and the reactor serves both.
  def test_tune_h2_configurations_keep_the_mode_defaults
    MODES.each do |candidate|
      snippet = Tana::CLI::Tune.config_snippet(candidate)
      refute_includes snippet, "config.protocol"

      serve(snippet) do
        assert_equal "200 HTTP/2 /h2", http2_result, candidate.label
        expected = candidate.mode == :reactor ? "200 HTTP/1.1 /h1" : "426"
        assert_equal expected, http1_result, candidate.label
      end
    end
  end

  def test_config_protocol_matches_the_command_line_in_both_modes
    [
      [":h2", "426", "200 HTTP/2 /h2"],
      [":both", "200 HTTP/1.1 /h1", "200 HTTP/2 /h2"],
      [":h1_websocket", "426", "200 HTTP/2 /h2"],
    ].each do |protocol, h1, h2|
      [[], ["--reactor"], ["--workers", "2"]].each do |flags|
        serve("Tana.configure { |config| config.protocol = #{protocol} }\n", *flags) do
          assert_equal h1, http1_result, "#{protocol} #{flags.inspect}"
          assert_equal h2, http2_result, "#{protocol} #{flags.inspect}"
        end
      end
    end
  end

  def test_command_line_flags_override_config_protocol
    serve("Tana.configure { |config| config.protocol = :h1 }\n", "--h2c") do
      assert_equal "426", http1_result
      assert_equal "200 HTTP/2 /h2", http2_result
    end
  end

  # ALPN on a TLS listener of `tana serve` follows config.protocol.
  def test_config_protocol_selects_alpn
    pems = certificates
    cert = File.join(@dir, "chain.pem")
    key = File.join(@dir, "key.pem")
    File.write(cert, pems[:chain])
    File.write(key, pems[:key])
    port = TCPServer.open("127.0.0.1", 0) { |server| server.local_address.ip_port }

    [[":h1", "http/1.1"], [":h2", "h2"], [":both", "h2"]].each do |protocol, selected|
      [[], ["--reactor"]].each do |flags|
        serve("Tana.configure { |config| config.protocol = #{protocol} }\n", "--port", port.to_s, "--tls-cert", cert, "--tls-key", key, *flags) do
          assert_equal selected, alpn(port, ["h2", "http/1.1"]), "#{protocol} #{flags.inspect}"
        end
      end
    end
  end

  def alpn(port, offer)
    context = OpenSSL::SSL::SSLContext.new
    context.verify_mode = OpenSSL::SSL::VERIFY_NONE
    context.alpn_protocols = offer
    tcp = TCPSocket.new("127.0.0.1", port)
    ssl = OpenSSL::SSL::SSLSocket.new(tcp, context)
    ssl.sync_close = true
    ssl.connect
    ssl.alpn_protocol
  ensure
    ssl&.close
  end

  def test_tls_options_need_a_tcp_listener
    path = File.join(@dir, "fd.sock")
    listener = UNIXServer.new(path)
    [[], ["--reactor"], ["--workers", "2"]].each do |flags|
      out, status = Open3.capture2e(
        RbConfig.ruby, "-I", File.expand_path("../../lib", __dir__), File.expand_path("../../exe/tana", __dir__), "serve", "none.ru",
        "--listen", "fd://#{listener.fileno}", "--tls-cert", "c", "--tls-key", "k", *flags,
        listener.fileno => listener.fileno,
      )
      assert_equal 2, status.exitstatus, out
    end
  ensure
    listener&.close
  end
end
