require "test_helper"
require "tana/client"
require "tana/server"
require "tana/server/http1"
require "tana/server/reactor"

# The first bytes of a connection that is neither HTTP/2 nor a request line
# that the HTTP/1.1 handler reads.
class TestFirstLine < Minitest::Test
  { threaded: Tana::Server, reactor: Tana::Server::Reactor }.each do |label, mode|
    define_method("test_http1_line_that_can_not_be_served_gets_an_http1_answer_#{label}") do
      with_server(mode) do |port|
        assert_equal "HTTP/1.1 414 URI Too Long", answer(port, "GET /#{"a" * 9000} HTTP/1.1\r\nHost: x\r\n\r\n")
        assert_equal "HTTP/1.1 400 Bad Request", answer(port, "GET /caf\u00e9 HTTP/1.1\r\nHost: x\r\n\r\n")
      end
    end

    define_method("test_other_bytes_get_a_goaway_#{label}") do
      with_server(mode) do |port|
        ["INVALID CONNECTION PREFACE\r\n\r\n", "\x16\x03\x01\x02\x00", "GET\x01 / HTTP/1.1\r\n\r\n", "a" * 9000].each do |bytes|
          refute_includes answer(port, bytes), "HTTP/1.1"
        end
      end
    end
  end

  def with_server(mode)
    server = mode.new(->(_, response) { response.deliver("ok") }, Tana::Server::Config.new)
    Tana::Server::HTTP1.enable(server) if mode == Tana::Server
    port = server.listen_tcp("127.0.0.1", 0)
    server.start
    yield port
  ensure
    server.stop(1.0)
  end

  def answer(port, bytes)
    socket = TCPSocket.new("127.0.0.1", port)
    socket.timeout = 5
    socket.write(bytes)
    socket.close_write
    socket.read.b.split("\r\n").first.to_s
  ensure
    socket&.close
  end

  def test_http1_only_server_returns_400_for_http1_2_and_bare_lf_first_line
    config = Tana::Server::Config.new
    config.protocol = :h1
    config.error_handler = ->(_, _) {}
    server = Tana::Server.new(->(_, res) { res.deliver("ok") }, config)
    Tana::Server::HTTP1.enable(server)
    port = server.listen_tcp("127.0.0.1", 0)
    server.start

    assert_equal "HTTP/1.1 400 Bad Request", answer(port, "GET / HTTP/1.2\r\nHost: x\r\n\r\n")
    assert_equal "HTTP/1.1 400 Bad Request", answer(port, "GET / HTTP/1.1\nHost: x\n\n")
  ensure
    server&.stop(1.0)
  end
end
