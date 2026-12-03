require "test_helper"
require "support/tls_helper"
require "fileutils"
require "rbconfig"
require "socket"
require "tmpdir"
require "tana"
require "tana/cli/command"
require "tana/cli/health"
require "tana/client"
require "tana/server/http1"
require "tana/server/tls"

class TestProtocolSelection < Minitest::Test
  include TanaTest
  include TLSTest

  ROOT = File.expand_path("../..", __dir__)

  def setup
    @dir = Dir.mktmpdir("tana-protocol")
    @socket = File.join(@dir, "tana.sock")
  end

  def teardown
    @server&.stop(1.0)
    FileUtils.remove_entry(@dir)
  end

  def tana(*arguments)
    [RbConfig.ruby, "-I", File.join(ROOT, "lib"), File.join(ROOT, "exe/tana"), *arguments]
  end

  def test_protocol_writer_sets_the_http1_flags
    config = Tana::Server::Config.new
    assert_nil config.protocol
    refute config.http1

    config.protocol = :h1
    assert_equal [:h1, true, false], [config.protocol, config.http1, config.http1_websocket]
    config.protocol = :both
    assert_equal [:both, true, false], [config.protocol, config.http1, config.http1_websocket]
    config.protocol = :h1_websocket
    assert_equal [:h1_websocket, false, true], [config.protocol, config.http1, config.http1_websocket]
    config.protocol = :h2c
    assert_equal [:h2, false, false], [config.protocol, config.http1, config.http1_websocket]
    config.protocol = nil
    assert_equal [nil, false, false], [config.protocol, config.http1, config.http1_websocket]

    error = assert_raises(ArgumentError) { config.protocol = :h3 }
    assert_includes error.message, "unknown Tana protocol :h3"
    assert_raises(ArgumentError) { config.protocol = "h1" }
  end

  def test_command_line_flags_set_the_protocol
    [
      [["--h1"], :h1, true, false],
      [["--h2c"], :h2, false, false],
      [["--h1", "--h2c"], :both, true, false],
      [["--h1-websocket"], :h1_websocket, false, true],
    ].each do |flags, protocol, http1, websocket|
      config = Tana::Server::Config.new
      config.protocol = :h1 unless flags == ["--h1"]
      options = Tana::CLI::Command.parse(flags.dup)
      Tana::CLI::Command.configure_app(config, options, nil, {})

      assert_equal [protocol, http1, websocket], [config.protocol, config.http1, config.http1_websocket], flags.inspect
    end

    config = Tana::Server::Config.new
    config.protocol = :h1_websocket
    Tana::CLI::Command.configure_app(config, {}, nil, {})
    assert_equal :h1_websocket, config.protocol, "no flag keeps the configured protocol"
  end

  def start_server(http1: true, tls_protocol: nil)
    config = Tana::Server::Config.new
    config.health_path = "/up"
    config.goaway_delay = 0.0
    config.error_handler = ->(_error, _context) {}
    @server = Tana::Server.new(App.new, config)
    Tana::Server::HTTP1.enable(@server) if http1
    @server.listen_unix(@socket)
    pems = certificates
    context = Tana::Server::TLS.context(pems[:chain], pems[:key], protocol: tls_protocol)
    @tls_port = Tana::Server::TLS.listen(@server, "127.0.0.1", 0, context)
    @tcp_port = @server.listen_tcp("127.0.0.1", 0)
    @server.start
  end

  class App
    def call(request, response)
      case request.path
      when "/raise" then raise "boom"
      when "/chunked"
        response.write("a" * 10)
        response.write("b" * 10)
        response.finish
      when "/large" then response.deliver("x" * 100_000)
      when "/interim"
        link = Tana::Fields.new(Tana::HTTP2::HPACK::Block.new)
        link.add("link", "</a.css>; rel=preload")
        response.informational(103, link)
        response.deliver("ok")
      else response.deliver("#{request.http_version} #{request.path}")
      end
    end
  end

  def test_health_h1_over_cleartext
    start_server

    assert Tana::CLI::Health.check(@socket, nil, 0, "/up", 2.0, http1: true)
    assert Tana::CLI::Health.check(@socket, nil, 0, "/plain", 2.0, http1: true)
    assert Tana::CLI::Health.check(nil, "127.0.0.1", @tcp_port, "/plain", 2.0, http1: true)
    assert Tana::CLI::Health.check(@socket, nil, 0, "/chunked", 2.0, http1: true)
    assert Tana::CLI::Health.check(@socket, nil, 0, "/interim", 2.0, http1: true)
    refute Tana::CLI::Health.check(@socket, nil, 0, "/raise", 2.0, http1: true)
    refute Tana::CLI::Health.check(@socket, nil, 0, "/large", 2.0, http1: true)
    refute Tana::CLI::Health.check(File.join(@dir, "absent.sock"), nil, 0, "/up", 2.0, http1: true)
    # HTTP/2 still works on the same listener.
    assert Tana::CLI::Health.check(@socket, nil, 0, "/up", 2.0)

    assert system(*tana("health", "--h1", "--unix", @socket))
    assert system(*tana("health", "--h1", "--port", @tcp_port.to_s, "--path", "/plain"))
    refute system(*tana("health", "--h1", "--unix", @socket, "--path", "/raise"))
  end

  def test_health_h1_against_an_http2_only_server
    start_server(http1: false)

    refute Tana::CLI::Health.check(@socket, nil, 0, "/up", 2.0, http1: true), "the 426 is not a pass"
    assert Tana::CLI::Health.check(@socket, nil, 0, "/up", 2.0)
  end

  def test_health_h1_over_tls
    start_server
    ca_file = File.join(@dir, "ca.pem")
    File.write(ca_file, certificates[:ca].to_pem)

    assert Tana::CLI::Health.check(nil, "127.0.0.1", @tls_port, "/up", 2.0, tls: true, tls_ca: ca_file, tls_sni: "localhost", http1: true)
    assert Tana::CLI::Health.check(nil, "127.0.0.1", @tls_port, "/up", 2.0, tls: true, tls_insecure: true, http1: true)
    refute Tana::CLI::Health.check(nil, "127.0.0.1", @tls_port, "/up", 2.0, tls: true, http1: true), "unknown CA"
    assert system(*tana("health", "--h1", "--tls", "--port", @tls_port.to_s, "--tls-ca", ca_file, "--tls-sni", "localhost"))
    assert system(*tana("health", "--h1", "--port", @tls_port.to_s, "--tls-insecure"))
  end

  def test_health_h1_over_tls_to_an_http2_only_listener
    start_server(tls_protocol: :h2)

    refute Tana::CLI::Health.check(nil, "127.0.0.1", @tls_port, "/up", 2.0, tls: true, tls_insecure: true, http1: true)
    assert Tana::CLI::Health.check(nil, "127.0.0.1", @tls_port, "/up", 2.0, tls: true, tls_insecure: true)
  end

  def test_health_rejects_conflicting_protocol_flags
    [
      ["--h1", "--h2", "--port", "1"],
      ["--h1", "--h2c", "--unix", @socket],
      ["--h1-websocket", "--unix", @socket],
    ].each do |arguments|
      system(*tana("health", *arguments), err: File::NULL)
      assert_equal 2, $?.exitstatus, arguments.inspect
    end
  end

  def test_threaded_http1_session_skips_the_engine
    server = Tana::Server.new(nil)
    server.config.protocol = :h1
    reader, writer = Socket.pair(:UNIX, :STREAM, 0)
    session = Tana::Server::Session.new(reader, server, nil, 1)
    assert_nil session.instance_variable_get(:@engine)
    session.goaway
    session.drain
    server.config.protocol = :both
    dual = Tana::Server::Session.new(writer, server, nil, 2)
    assert_instance_of Tana::HTTP2::Connection, dual.instance_variable_get(:@engine)
  ensure
    reader&.close
    writer&.close
  end

  def test_threaded_http1_partial_preface_times_out
    @server = Tana::Server.new(nil)
    @server.config.protocol = :h1
    @server.config.preface_timeout = 0.1
    @server.listen_unix(@socket)
    @server.start
    UNIXSocket.open(@socket) do |io|
      io.write("GE")
      assert io.wait_readable(2)
      assert_nil io.read(1)
      assert_equal 1, @server.counters.event("timeout.preface")
    end
  end
end
