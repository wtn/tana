require "objspace"
require "server/test_server_http1"
require "tana/server/reactor"

# Runs the full HTTP/1.1 server matrix from TestServerHTTP1 against
# Tana::Server::Reactor so threaded and reactor modes stay in parity.
class TestServerHTTP1Reactor < TestServerHTTP1
  # Thread-pool queueing and exhaustion do not apply to the Fiber reactor.
  undef_method :test_queued_request_wakes_when_inline_request_finishes
  undef_method :test_pool_exhaustion_returns_503
  undef_method :test_fresh_http1_connections_reuse_pool_threads
  undef_method :test_stop_waits_for_a_request_on_the_reader
  undef_method :test_refused_request_body_is_drained_before_close
  # The reactor reads when the socket is ready and has no thread handler.
  undef_method :test_keep_alive_connection_waits_for_the_next_request_before_it_reads

  def start_http1(app = HTTP1App.new, &block)
    @http1_app = app
    start_server(app) do |config|
      config.health_path = "/up"
      block&.call(config)
    end
    @server.stop(1.0)
    @server = Tana::Server::Reactor.new(app, @server.config)
    @server.listen_unix(@path)
    @server.start
  end

  def test_read_chunk_is_sized_to_one_read
    reader, writer = IO.pipe
    reactor = Tana::Server::Reactor.new(HTTP1App.new)
    connection = Tana::Server::Reactor::HTTP1Connection.new(reactor, reader, nil, Tana::Request::HTTP, 1, binary(""))
    chunk = connection.instance_variable_get(:@chunk)

    assert_operator ObjectSpace.memsize_of(chunk), :<=, Tana::Server::HTTP1::Serving::READ_SIZE + 64
  ensure
    reader&.close
    writer&.close
  end

  def test_head_reads_share_scratch_only_within_a_reactor
    reactor = Tana::Server::Reactor.new(HTTP1App.new)
    other = Tana::Server::Reactor.new(HTTP1App.new)
    first, second, third = [reactor, reactor, other].map do |server|
      Tana::Server::Reactor::HTTP1Connection.new(server, nil, nil, Tana::Request::HTTP, 1, binary(""))
    end
    chunk = first.instance_variable_get(:@chunk)
    assert_same chunk, second.instance_variable_get(:@chunk)
    refute_same chunk, third.instance_variable_get(:@chunk)
    refute_same first.instance_variable_get(:@buffer), second.instance_variable_get(:@buffer)
  end

  def test_closing_connections_reuse_the_parser_without_sharing_fields
    seen = Queue.new
    start_http1(lambda do |request, response|
      seen << request.fields
      response.deliver("ok")
    end)
    parsers = %w[first second].map do |value|
      io = peer
      io.write("GET / HTTP/1.1\r\nHost: example.test\r\nX-Test: #{value}\r\nConnection: close\r\n\r\n")
      assert_equal "ok", io.read_response[2]
      assert io.eof?
      @server.instance_variable_get(:@http1_parser)
    end
    assert_instance_of Tana::HTTP1::Request, parsers.first
    assert_same parsers.first, parsers.last
    assert_equal "first", seen.pop(true)["x-test"]
    assert_equal "second", seen.pop(true)["x-test"]
  end

  def test_interleaved_heads_and_bodies_stay_on_their_connections
    start_http1
    peers = Array.new(8) { peer }
    peers.each { |io| io.write("GET / HTTP/1.1\r\nHost: example.test\r\n\r\n") }
    peers.each { |io| assert_equal "hello HTTP/1.1", io.read_response[2] }
    peers.each_with_index do |io, index|
      io.write("POST /echo HTTP/1.1\r\nHost: example.test\r\nContent-Length: #{100 + index}")
    end
    peers.reverse_each { |io| io.write("\r\n\r\n") }
    peers.each_with_index { |io, index| io.write(index.to_s * (100 + index)) }
    peers.each_with_index { |io, index| assert_equal index.to_s * (100 + index), io.read_response[2] }
  end
end
