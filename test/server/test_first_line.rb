require "test_helper"
require "tana/client"
require "tana/server"
require "tana/server/http1"
require "tana/server/reactor"

# The first bytes of a connection that is neither HTTP/2 nor a request line
# that the HTTP/1.1 handler reads.
class TestFirstLine < Minitest::Test
  IMF_DATE = /\r\ndate: [A-Z][a-z]{2}, \d{2} [A-Z][a-z]{2} \d{4} \d{2}:\d{2}:\d{2} GMT\r\n/i

  { threaded: Tana::Server, reactor: Tana::Server::Reactor }.each do |label, mode|
    define_method("test_http1_line_that_can_not_be_served_gets_an_http1_answer_#{label}") do
      with_server(mode) do |port|
        long_raw = raw_answer(port, "GET /#{"a" * 9000} HTTP/1.1\r\nHost: x\r\n\r\n")
        assert_equal "HTTP/1.1 414 URI Too Long", long_raw.split("\r\n").first.to_s
        assert_match IMF_DATE, long_raw

        bad_raw = raw_answer(port, "GET /caf\u00e9 HTTP/1.1\r\nHost: x\r\n\r\n")
        assert_equal "HTTP/1.1 400 Bad Request", bad_raw.split("\r\n").first.to_s
        assert_match IMF_DATE, bad_raw
      end
    end

    define_method("test_other_bytes_get_a_goaway_#{label}") do
      with_server(mode) do |port|
        ["INVALID CONNECTION PREFACE\r\n\r\n", "\x16\x03\x01\x02\x00", "GET\x01 / HTTP/1.1\r\n\r\n", "a" * 9000].each do |bytes|
          refute_includes answer(port, bytes), "HTTP/1.1"
        end
      end
    end

    define_method("test_http1_only_server_returns_400_with_date_for_http1_2_and_bare_lf_first_line_#{label}") do
      config = Tana::Server::Config.new
      config.protocol = :h1
      config.error_handler = ->(_, _) {}
      server = mode.new(->(_, res) { res.deliver("ok") }, config)
      Tana::Server::HTTP1.enable(server) if mode == Tana::Server
      port = server.listen_tcp("127.0.0.1", 0)
      server.start

      ["GET / HTTP/1.2\r\nHost: x\r\n\r\n", "GET / HTTP/1.1\nHost: x\n\n"].each do |request|
        raw = raw_answer(port, request)
        assert_equal "HTTP/1.1 400 Bad Request", raw.split("\r\n").first.to_s
        assert_match IMF_DATE, raw
      end
    ensure
      server&.stop(1.0)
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

  def raw_answer(port, bytes)
    socket = TCPSocket.new("127.0.0.1", port)
    socket.timeout = 5
    socket.write(bytes)
    socket.close_write
    socket.read.b
  ensure
    socket&.close
  end

  def answer(port, bytes)
    raw_answer(port, bytes).split("\r\n").first.to_s
  end
end
