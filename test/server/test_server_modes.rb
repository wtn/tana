require "test_helper"
require "support/server_modes"
require "tana/client"

class TestServerModes < Minitest::Test
  include ServerModes
  include TanaTest

  MODES.each do |mode|
    define_method("test_#{mode}_cancel_stream_and_reuse_connection") do
      ready = Queue.new
      cancelled = Queue.new
      app = lambda do |request, response|
        if request.path == "/events"
          response.sse do |stream|
            stream.comment("open")
            ready << true
            wait_until(timeout: 2) { stream.cancelled? }
            cancelled << true
          end
        else
          response.deliver("ok")
        end
      end

      serve(mode, app) do |port|
        client = Tana::Client.tcp("127.0.0.1", port, timeout: 3)
        client.start
        headers = [[":method", "GET"], [":scheme", "http"], [":authority", "localhost"], [":path", "/events"]]
        client.send_headers(1, headers, true)
        assert ready.pop(timeout: 3)
        events = Tana::Client::Response.new
        while events.body.empty?
          refute client.send(:read_stream_frame, 1, events)
        end
        assert_equal 200, events.status
        frame = Tana::HTTP2::Frame
        client.send_frame(frame::RST_STREAM, 0, 1, [frame::CANCEL].pack("N"))
        assert cancelled.pop(timeout: 3)
        client.send_headers(3, headers[0..2] + [[":path", "/"]], true)
        result = Tana::Client::Response.new
        client.send(:read_response, 3, result)
        assert_equal [200, "ok"], [result.status, result.body]
      ensure
        client&.close
      end
    end

    define_method("test_#{mode}_websocket_echo") do
      app = lambda do |request, response|
        socket = response.accept_websocket(request)
        socket.write(socket.read)
      end
      serve(mode, app) do |port|
        TCPSocket.open("127.0.0.1", port) do |socket|
          socket.timeout = 3
          socket.write(
            "GET /ws HTTP/1.1\r\nHost: localhost\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n" \
            "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n\r\n",
          )
          assert_match(/\AHTTP\/1.1 101 /, socket.gets("\r\n\r\n"))
          socket.write("\x81\x82\x01\x02\x03\x04ik".b)
          assert_equal "\x81\x02hi".b, socket.read(4)
        end
      end
    end
  end

  def serve(mode, app)
    config = Tana::Server::Config.new
    config.protocol = :both
    config.goaway_delay = 0
    server = build_server(mode, config, app)
    port = server.listen_tcp("127.0.0.1", 0)
    server.start
    if mode != :threaded
      expected = mode == :select ? Tana::Server::Scheduler : Tana::Server::IOEventScheduler
      assert_instance_of expected, server.scheduler
    end
    yield port
  ensure
    server&.stop(1)
  end
end
