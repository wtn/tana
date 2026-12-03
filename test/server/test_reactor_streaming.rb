require "test_helper"
require "socket"
require "tmpdir"
require "tana/client"
require "tana/http1/chunked"
require "tana/request"
require "tana/response"
require "tana/server/reactor"
require "tana/sse"

class TestReactorStreaming < Minitest::Test
  def setup
    @dir = Dir.mktmpdir("tana-sendfile")
    @file = File.join(@dir, "hello.txt")
    File.binwrite(@file, "0123456789abcdefghij")
  end

  def teardown
    FileUtils.remove_entry(@dir) if @dir && Dir.exist?(@dir)
  end

  def test_sse_streaming_over_reactor_http1_and_http2
    app = Class.new do
      def call(request, response)
        start = (request.last_event_id || "0").to_i
        response.sse do |sse|
          sse.comment("open")
          sse.event("tok-#{start + 1}", event: "token", id: (start + 1).to_s)
          sleep(0.01)
          sse.event("tok-#{start + 2}", event: "token", id: (start + 2).to_s)
        end
      end
    end.new

    Dir.mktmpdir("tana-sse") do |dir|
      path = File.join(dir, "server.sock")
      server = Tana::Server::Reactor.new(app, Tana::Server::Config.new)
      server.listen_unix(path)
      server.start
      begin
        # HTTP/2
        client = Tana::Client.unix(path, timeout: 5.0)
        client.start
        begin
          r = client.request("GET", "/events", [["last-event-id", "10"]])
          assert_equal 200, r.status
          assert_equal "text/event-stream; charset=utf-8", r.fields["content-type"]
          assert_equal ": open\nevent: token\nid: 11\ndata: tok-11\n\nevent: token\nid: 12\ndata: tok-12\n\n", r.body
        ensure
          client.close
        end

        # HTTP/1.1 chunked
        sock = UNIXSocket.new(path)
        begin
          sock.write("GET /events HTTP/1.1\r\nHost: example.test\r\nLast-Event-ID: 20\r\nConnection: close\r\n\r\n")
          raw = sock.read
          head, rest = raw.split("\r\n\r\n", 2)
          assert_includes head, "HTTP/1.1 200 OK"
          assert_includes head, "content-type: text/event-stream; charset=utf-8"
          assert_includes head, "transfer-encoding: chunked"
          dec = Tana::HTTP1::Chunked.new
          dec.feed(rest)
          assert dec.done?
          assert_equal ": open\nevent: token\nid: 21\ndata: tok-21\n\nevent: token\nid: 22\ndata: tok-22\n\n", dec.take_data
        ensure
          sock.close
        end
      ensure
        server.stop(2.0)
      end
    end
  end

  def test_send_file_over_reactor_http2_and_http1
    file_path = @file
    app = Class.new do
      define_method(:call) do |request, response|
        response.send_file(file_path, request: request, chunk_size: 8)
      end
    end.new

    socket_path = File.join(@dir, "server.sock")
    server = Tana::Server::Reactor.new(app, Tana::Server::Config.new)
    server.listen_unix(socket_path)
    server.start
    begin
      c = Tana::Client.unix(socket_path, timeout: 5.0)
      c.start
      begin
        r = c.request("GET", "/hello.txt", [["range", "bytes=5-14"]])
        assert_equal 206, r.status
        assert_equal "bytes 5-14/20", r.fields["content-range"]
        assert_equal "56789abcde", r.body

        r304 = c.request("GET", "/hello.txt", [["if-none-match", r.fields["etag"]]])
        assert_equal 304, r304.status
        assert_equal "", r304.body
      ensure
        c.close
      end

      s = UNIXSocket.new(socket_path)
      begin
        s.write("GET /hello.txt HTTP/1.1\r\nHost: example.test\r\nConnection: close\r\n\r\n")
        raw = s.read
        assert_includes raw, "HTTP/1.1 200 OK"
        assert_includes raw, "0123456789abcdefghij"
      ensure
        s.close
      end
    ensure
      server.stop(2.0)
    end
  end
end
