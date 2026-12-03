require "test_helper"
require "stringio"
require "tana/client"
require "tana/cli/command"
require "tana/rack"
require "tana/server/http1"

class TestResponseWrappers < Minitest::Test
  def with_wrapper(option, app)
    config = Tana::CLI::Command.configure_app(Tana::Server::Config.new, { option => "true" }, nil)
    server = Tana::Server.new(Tana::CLI::Command.wrap_app(app, config), config)
    Tana::Server::HTTP1.enable(server)
    port = server.listen_tcp("127.0.0.1", 0)
    server.start
    yield port
  ensure
    server&.stop
  end

  %w[--compress --x-sendfile].each do |option|
    define_method("test_#{option.delete_prefix("--").tr("-", "_")}_forwards_hints_and_sse") do
      app = lambda do |_request, response|
        hints = Tana::Fields.new(Tana::HTTP2::HPACK::Block.new)
        hints.add("link", "</app.css>; rel=preload")
        response.informational(103, hints)
        response.sse { |stream| stream.comment("ready") }
      end
      with_wrapper(option, app) do |port|
        TCPSocket.open("127.0.0.1", port) do |socket|
          socket.timeout = 3
          socket.write("GET / HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n")
          hints, head, body = socket.read.split("\r\n\r\n", 3)
          assert_match(/\AHTTP\/1.1 103 /, hints)
          assert_includes hints, "</app.css>; rel=preload"
          assert_match(/\AHTTP\/1.1 200 /, head)
          assert_includes head, "text/event-stream"
          assert_includes body, ": ready\n"
        end
      end
    end
  end

  def test_compression_preserves_finish_callback
    assert_finish_callback("--compress")
  end

  def test_sendfile_preserves_finish_callback
    assert_finish_callback("--x-sendfile")
  end

  def assert_finish_callback(option)
    statuses = []
    app = lambda do |_req, res|
      res.on_finish(->(finished) { statuses << finished.status })
      res.deliver("done")
    end
    with_wrapper(option, app) do |port|
      client = Tana::Client.tcp("127.0.0.1", port)
      client.start
      result = client.request("GET", "/", [["accept-encoding", "gzip"]])
      assert_equal 200, result.status
    ensure
      client&.close
    end
    assert_equal [200], statuses
  end

  def test_compression_preserves_rack_upgrade
    assert_rack_upgrade("--compress")
  end

  def test_sendfile_preserves_rack_upgrade
    assert_rack_upgrade("--x-sendfile")
  end

  def test_compression_preserves_rack_protocol
    assert_rack_upgrade("--compress", protocol: true)
  end

  def test_sendfile_preserves_rack_protocol
    assert_rack_upgrade("--x-sendfile", protocol: true)
  end

  def assert_rack_upgrade(option, protocol: false)
    errors = StringIO.new
    app = lambda do |env|
      if protocol
        [101, { "rack.protocol" => "websocket" }, ->(stream) { stream.close }]
      else
        env.fetch("tana.websocket").accept
        [200, {}, ->(connection) { connection.close }]
      end
    end
    with_wrapper(option, Tana::Rack::Adapter.new(app, errors: errors)) do |port|
      TCPSocket.open("127.0.0.1", port) do |socket|
        socket.timeout = 3.0
        socket.write(
          "GET / HTTP/1.1\r\nHost: example.test\r\nUpgrade: websocket\r\n" \
          "Connection: Upgrade\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n" \
          "Sec-WebSocket-Version: 13\r\nAccept-Encoding: gzip\r\n\r\n",
        )
        assert_equal "HTTP/1.1 101 Switching Protocols\r\n", socket.gets, -> { errors.string.lines.first.to_s }
      end
    end
  end

  def test_sendfile_intercepts_first_rack_write
    app = ->(_env) { [200, { "x-sendfile" => __FILE__ }, ["fall", "back"]] }
    with_wrapper("--x-sendfile", Tana::Rack::Adapter.new(app)) do |port|
      client = Tana::Client.tcp("127.0.0.1", port)
      client.start
      result = client.request("GET", "/download")
      assert_equal 200, result.status
      assert_nil result.fields["x-sendfile"]
      assert_equal File.binread(__FILE__), result.body
    ensure
      client&.close
    end
  end
end
