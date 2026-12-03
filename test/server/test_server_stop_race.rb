require "test_helper"
require "socket"
require "tana/client"
require "tana/server"
require "tana/server/http1"

# A connection accepted before Server#stop whose first request comes
# after stop began: the server reads that request and answers it.
class TestServerStopRace < Minitest::Test
  include TanaTest

  def setup
    config = Tana::Server::Config.new
    config.goaway_delay = 0.0
    config.drain_timeout = 2.0
    @server = Tana::Server.new(->(_request, response) { response.deliver("served") }, config)
    Tana::Server::HTTP1.enable(@server)
    @port = @server.listen_tcp("127.0.0.1", 0)
    @server.start
  end

  def teardown
    @server.stop(1.0)
  end

  # Opens a connection, waits for the server to take it, and starts
  # stop on a thread.
  def connect_then_stop
    socket = TCPSocket.new("127.0.0.1", @port)
    socket.timeout = 5.0
    wait_until { @server.connection_count == 1 }
    @stopper = Thread.new { @server.stop(2.0) }
    wait_until { @server.stopping? }
    socket
  end

  # A recycling cluster worker stops accepting first: the open
  # connections are served, and a new connection is refused.
  def test_stop_accepting_keeps_open_connections
    client = Tana::Client.tcp("127.0.0.1", @port)
    client.start
    @server.stop_accepting

    assert_equal "served", client.request("GET", "/").body
    assert_raises(Errno::ECONNREFUSED) { TCPSocket.new("127.0.0.1", @port) }
    refute @server.stopping?
  ensure
    client&.close
  end

  def test_http1_request_after_stop_began
    socket = connect_then_stop
    socket.write("GET / HTTP/1.1\r\nhost: localhost\r\n\r\n")
    raw = socket.read

    assert_match(%r{\AHTTP/1.1 200 }, raw)
    assert_includes raw.downcase, "connection: close"
    assert raw.end_with?("served")
    assert @stopper.join(5.0)
  ensure
    socket&.close
  end

  def test_http2_request_after_stop_began
    client = Tana::Client.new(connect_then_stop, timeout: 5.0)
    client.start
    response = client.request("GET", "/")

    assert_equal 200, response.status
    assert_equal "served", response.body
    assert @stopper.join(5.0)
  ensure
    client&.close
  end
end
