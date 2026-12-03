require "test_helper"
require "support/tls_helper"
require "rack/lint"
require "stringio"
require "tana/client"
require "tana/rack"
require "tana/server/compress"
require "tana/server/http1"
require "tana/server/static"
require "tana/server/reactor"
require "tana/server/tls"

class TestRackHijack < Minitest::Test
  include TLSTest

  def start_server(mode, tls: false, wrapped: false, &app)
    @errors = StringIO.new
    adapter = Tana::Rack::Adapter.new(Rack::Lint.new(app), errors: @errors)
    adapter = Tana::Server::Compress.new(Tana::Server::Static.new(adapter, x_sendfile: true)) if wrapped
    @server = mode.new(adapter)
    Tana::Server::HTTP1.enable(@server) if mode == Tana::Server
    @port = if tls
      context = Tana::Server::TLS.context(certificates[:chain], certificates[:key])
      if mode == Tana::Server
        Tana::Server::TLS.listen(@server, "127.0.0.1", 0, context)
      else
        @server.listen_tls("127.0.0.1", 0, context)
      end
    else
      @server.listen_tcp("127.0.0.1", 0)
    end
    @server.start
    @client = TCPSocket.new("127.0.0.1", @port)
    @client.timeout = 3
  end

  def teardown
    @client&.close
    @io&.close
    @server&.stop
  end

  [Tana::Server, Tana::Server::Reactor].each do |mode|
    suffix = mode == Tana::Server ? "threaded" : "reactor"

    define_method("test_handoff_#{suffix}") do
      done = Queue.new
      start_server(mode) do |env|
        hijack = env.fetch("rack.hijack")
        @io = hijack.call
        @io.timeout = 3
        @io.write("raw\n")
        env.fetch("rack.response_finished") << ->(*) { done << :finished }
        body = Object.new
        body.define_singleton_method(:each) { raise "consumed ignored response" }
        body.define_singleton_method(:close) { done << :closed }
        begin
          hijack.call
        rescue IOError
          done << :rejected
        end
        done << env.key?("rack.hijack?")
        [200, {}, body]
      end

      @client.write("GET / HTTP/1.1\r\nHost: localhost\r\n\r\nfirst")
      assert_equal "raw\n", @client.gets, @errors.string
      assert_equal [:rejected, false, :closed, :finished], Array.new(4) { done.pop(timeout: 1) }
      assert_kind_of IO, @io
      @server.stop
      @server = nil
      assert_equal "first", @io.read(5)
      @client.write("later")
      assert_equal "later", @io.read(5)
      @io.write("last")
      @io.close
      assert_equal "last", @client.read
      assert_empty @errors.string
    end

    define_method("test_unread_input_#{suffix}") do
      start_server(mode) do |env|
        first = env.fetch("rack.input").read(2)
        @io = env.fetch("rack.hijack").call
        @io.timeout = 3
        @io.write(first + ":" + @io.read(7))
        @io.close
        [200, {}, []]
      end
      @client.write("POST / HTTP/1.1\r\nHost: localhost\r\nContent-Length: 5\r\n\r\nabcdeTAIL")
      assert_equal "ab:cdeTAIL", @client.read
      assert_empty @errors.string
    end

    define_method("test_keep_alive_#{suffix}") do
      previous = nil
      start_server(mode) do |env|
        if previous
          begin
            previous.call
          rescue IOError
            @io = env.fetch("rack.hijack").call
            @io.write("second")
            @io.close
          end
        else
          previous = env.fetch("rack.hijack")
        end
        [200, { "content-length" => "5" }, ["first"]]
      end
      @client.write("GET / HTTP/1.1\r\nHost: localhost\r\n\r\n" * 2)
      assert_equal "firstsecond", @client.read.split("\r\n\r\n", 2).last
      assert_empty @errors.string
    end

    define_method("test_hijack_from_app_fiber_#{suffix}") do
      start_server(mode) do |env|
        @io = Fiber.new { env.fetch("rack.hijack").call }.resume
        @io.write("from fiber")
        @io.close
        [200, {}, []]
      end
      @client.write("GET / HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n")
      assert_equal "from fiber", @client.read
      assert_empty @errors.string
    end

    define_method("test_spooled_fixed_input_#{suffix}") do
      start_server(mode) do |env|
        value = "#{env.key?("rack.hijack")}:#{env.fetch("CONTENT_LENGTH")}:#{env.fetch("rack.input").read}"
        [200, { "content-length" => value.bytesize.to_s }, [value]]
      end
      @server.config.body_buffer_limit = 3
      @client.write("POST / HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\nContent-Length: 4\r\n\r\nabcd")
      assert_equal "false:4:abcd", @client.read.split("\r\n\r\n", 2).last
      assert_empty @errors.string
    end

    define_method("test_decoded_chunked_input_#{suffix}") do
      start_server(mode) do |env|
        value = "#{env.key?("rack.hijack")}:#{env.fetch("rack.input").read}"
        [200, { "content-length" => value.bytesize.to_s }, [value]]
      end
      @client.write("POST / HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\nTransfer-Encoding: chunked\r\n\r\n3\r\nabc\r\n0\r\n\r\n")
      assert_equal "false:abc", @client.read.split("\r\n\r\n", 2).last
      assert_empty @errors.string
    end

    define_method("test_response_wrappers_#{suffix}") do
      start_server(mode, wrapped: true) do |env|
        @io = env.fetch("rack.hijack").call
        @io.write("raw")
        @io.close
        [200, { "x-sendfile" => __FILE__ }, []]
      end
      @client.write("GET / HTTP/1.1\r\nHost: localhost\r\nAccept-Encoding: gzip\r\nConnection: close\r\n\r\n")
      assert_equal "raw", @client.read
      assert_empty @errors.string
    end

    define_method("test_upgrade_#{suffix}") do
      start_server(mode) do |env|
        @io = env.fetch("rack.hijack").call
        @io.timeout = 3
        @io.write("HTTP/1.1 101 Switching Protocols\r\n\r\n", @io.read(3))
        @io.close
        [200, {}, []]
      end
      @client.write(
        "GET / HTTP/1.1\r\nHost: localhost\r\nConnection: Upgrade\r\nUpgrade: websocket\r\n" \
        "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n\r\nraw",
      )
      assert_equal "HTTP/1.1 101 Switching Protocols\r\n\r\nraw", @client.read
      assert_empty @errors.string
    end

    define_method("test_hijack_absent_on_tls_#{suffix}") do
      start_server(mode, tls: true) { |env| [200, { "content-length" => "5" }, [env.key?("rack.hijack").to_s]] }
      context = OpenSSL::SSL::SSLContext.new
      store = OpenSSL::X509::Store.new
      store.add_cert(certificates[:ca])
      context.set_params(cert_store: store)
      context.alpn_protocols = ["http/1.1"]
      ssl = OpenSSL::SSL::SSLSocket.new(@client, context)
      ssl.hostname = "localhost"
      ssl.connect
      ssl.write("GET / HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n")
      assert_equal "false", ssl.read.split("\r\n\r\n", 2).last
      assert_empty @errors.string
    ensure
      ssl&.close
    end

    define_method("test_hijack_absent_on_http2_#{suffix}") do
      start_server(mode) { |env| [200, {}, [env.key?("rack.hijack").to_s]] }
      @client.close
      client = Tana::Client.tcp("127.0.0.1", @port)
      client.start
      assert_equal "false", client.request("GET", "/").body
    ensure
      client&.close
    end
  end
end
