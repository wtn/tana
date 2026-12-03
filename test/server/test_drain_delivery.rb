require "test_helper"
require "tana/client"
require "tana/server"
require "tana/server/reactor"

# A drain closes a connection whose client still sends.
class TestDrainDelivery < Minitest::Test
  BODY = 600_000

  { threaded: Tana::Server, reactor: Tana::Server::Reactor }.each do |label, mode|
    define_method("test_a_late_frame_does_not_cut_the_last_response_#{label}") do
      config = Tana::Server::Config.new
      config.goaway_delay = 0.0
      config.linger_timeout = 3.0
      entered = Queue.new
      app = lambda do |_, response|
        entered << true
        sleep(0.2)
        response.deliver("r" * BODY)
      end
      server = mode.new(app, config)
      port = server.listen_tcp("127.0.0.1", 0)
      server.start
      socket = Socket.new(:INET, :STREAM)
      socket.setsockopt(Socket::SOL_SOCKET, Socket::SO_RCVBUF, 16_384)
      socket.connect(Socket.sockaddr_in(port, "127.0.0.1"))
      client = Tana::Client.new(socket, timeout: 10.0)
      client.start(2_000_000)
      client.send_headers(1, [[":method", "GET"], [":scheme", "http"], [":authority", "x"], [":path", "/"]], true)
      entered.pop
      stopper = Thread.new { server.stop(5.0) }
      sleep(0.4)
      # Input that the server does not read any more.
      5.times { client.send_frame(Tana::HTTP2::Frame::PING, 0, 0, "12345678") }
      sleep(0.3)
      received = 0
      while (type = client.read_frame) >= 0
        received += client.frame_payload.bytesize if type == Tana::HTTP2::Frame::DATA
        sleep(0.001)
      end
      assert_equal BODY, received
      stopper.join(10)
    ensure
      client&.close
      server&.stop(0.1)
    end
  end
end
