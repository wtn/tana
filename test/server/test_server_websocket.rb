require "support/server_helper"
require "tana/websocket"
require "tana/websocket/decoder"

# WebSockets over extended CONNECT (RFC 8441) against a Tana::Server.
class TestServerWebSocket < Minitest::Test
  include ServerTest

  WS = Tana::WebSocket
  Decoder = Tana::WebSocket::Decoder
  KEY = "\x37\xfa\x21\x3d".b.freeze
  CONNECT = [
    [":method", "CONNECT"], [":scheme", "http"], [":authority", "localhost"], [":path", "/cable"], [":protocol", "websocket"],
    ["sec-websocket-version", "13"], ["origin", "http://localhost"],
  ].freeze

  # One WebSocket of the test client: a stream and a frame decoder.
  class Socket
    attr_reader :response

    def initialize(client, stream_id, pairs = CONNECT)
      @client = client
      @stream_id = stream_id
      @response = Tana::Client::Response.new
      @decoder = Decoder.new(16_777_216, false)
      @seen = 0
      @ended = false
      @client.send_headers(stream_id, pairs, false)
      read until @response.status != 0 || @ended
    end

    def read
      @ended = @client.send(:read_stream_frame, @stream_id, @response)
    end

    def ended?
      @ended
    end

    def compression=(value)
      @decoder.compression = value
    end

    def compressed?
      @decoder.compressed
    end

    def send_frame(opcode, payload, fin: true)
      @client.send_data(@stream_id, WS.append_masked("".b, opcode, payload, fin, KEY), false)
    end

    def send_raw(bytes, end_stream = false)
      @client.send_data(@stream_id, bytes, end_stream)
    end

    # [event, payload], or [:close, code, reason], or nil at the end
    # of the stream.
    def next_event
      loop do
        if @response.body.bytesize > @seen
          @decoder.feed(@response.body.byteslice(@seen, @response.body.bytesize - @seen))
          @seen = @response.body.bytesize
        end
        event = @decoder.next_event
        return [:close, @decoder.close_code, @decoder.payload] if event == Decoder::CLOSE_FRAME
        return [event, @decoder.payload] if event != Decoder::NONE
        return nil if @ended

        read
      end
    end

    def read_to_end
      read until @ended
    end
  end

  def test_echo_and_close
    start_server
    socket = Socket.new(client, 1)

    assert_equal 200, socket.response.status
    assert_nil socket.response.fields["content-length"]
    assert_equal "tana-tunnel", @app.seen.pop
    socket.send_frame(WS::TEXT, "café")

    assert_equal [Decoder::TEXT_MESSAGE, "echo café"], socket.next_event
    socket.send_frame(WS::BINARY, "\x00\xff".b)

    assert_equal [Decoder::BINARY_MESSAGE, "\x00\xff".b], socket.next_event
    socket.send_frame(WS::PING, "p")

    assert_equal [Decoder::PONG_FRAME, "p"], socket.next_event
    socket.send_frame(WS::CLOSE, "\x03\xe8bye".b)

    assert_equal [:close, 1000, ""], socket.next_event
    assert_nil socket.next_event
    assert_predicate socket, :ended?
    assert_equal "1000 ", @app.seen.pop
    assert_equal 1, @server.counters.event("dispatch.tunnel")
  end

  def test_fragments_and_a_large_message
    start_server
    socket = Socket.new(client, 1)
    socket.send_frame(WS::TEXT, "Hel", fin: false)
    socket.send_frame(WS::PING, "")
    socket.send_frame(WS::CONTINUATION, "lo")

    assert_equal [Decoder::PONG_FRAME, ""], socket.next_event
    assert_equal [Decoder::TEXT_MESSAGE, "echo Hello"], socket.next_event
    payload = Random.new(1).bytes(40_000)
    frame = WS.append_masked("".b, WS::BINARY, payload, true, KEY)
    socket.send_raw(frame.byteslice(0, 16_000))
    socket.send_raw(frame.byteslice(16_000, 16_000))
    socket.send_raw(frame.byteslice(32_000, frame.bytesize - 32_000))

    assert_equal [Decoder::BINARY_MESSAGE, payload], socket.next_event
  end

  def test_app_leaves_and_the_server_closes
    start_server
    socket = Socket.new(client, 1)
    socket.send_frame(WS::TEXT, "leave")

    assert_equal [:close, 1000, ""], socket.next_event
    socket.send_frame(WS::CLOSE, "\x03\xe8".b)

    assert_nil socket.next_event
    assert_predicate socket, :ended?
  end

  def test_protocol_error_closes_with_1002
    start_server
    socket = Socket.new(client, 1)
    socket.send_raw(WS.append("".b, WS::TEXT, "no mask", true))

    assert_equal [:close, 1002, "WEBSOCKET-MASK"], socket.next_event
    assert_nil socket.next_event
    assert_equal "1002 WEBSOCKET-MASK", @app.seen.tap(&:pop).pop
  end

  def test_stream_end_with_no_close_frame
    start_server
    connection = client
    socket = Socket.new(connection, 1)
    @app.seen.pop
    socket.send_raw("", true)
    socket.read_to_end

    assert_equal "1006 ", @app.seen.pop
    assert_equal "hello", connection.request("GET", "/").body
  end

  def test_requests_beside_a_websocket_on_one_connection
    start_server
    connection = client
    socket = Socket.new(connection, 1)

    assert_equal "hello", connection.request("GET", "/").body
    socket.send_frame(WS::TEXT, "x")

    assert_equal [Decoder::TEXT_MESSAGE, "echo x"], socket.next_event
    assert_equal "hello", connection.request("GET", "/").body
  end

  def test_app_error_in_the_tunnel_resets_the_stream
    start_server
    connection = client
    socket = Socket.new(connection, 1)
    socket.send_frame(WS::TEXT, "raise")
    socket.read_to_end

    assert_equal Frame::INTERNAL_ERROR, socket.response.reset_code
    assert_equal "hello", connection.request("GET", "/").body
  end

  # RFC 6455 4.2.2: the answer names the version the server speaks.
  def test_another_version_is_a_426
    start_server
    connection = client
    pairs = CONNECT.map { |name, value| name == "sec-websocket-version" ? [name, "8"] : [name, value] }
    socket = Socket.new(connection, 1, pairs)
    socket.read_to_end

    assert_equal 426, socket.response.status
    assert_equal "13", socket.response.fields["sec-websocket-version"]
    assert_equal "WEBSOCKET-VERSION", socket.response.body
    assert_equal 200, Socket.new(connection, 3).response.status
  end

  def test_subprotocol
    start_server
    socket = Socket.new(client, 1, CONNECT + [["sec-websocket-protocol", "chat, superchat"]])

    assert_equal 200, socket.response.status
    assert_equal "chat", socket.response.fields["sec-websocket-protocol"]
  end

  def test_retry_after_at_the_tunnel_limit
    start_server do |config|
      config.max_tunnels = 0
      config.tunnel_retry_after = 5
    end
    socket = Socket.new(client, 1)

    assert_equal 503, socket.response.status
    assert_equal "5", socket.response.fields["retry-after"]
  end

  def path_pairs(path)
    CONNECT.map { |name, value| name == ":path" ? [name, path] : [name, value] }
  end

  def test_ping_after_silence_and_a_pong_keeps_the_tunnel
    start_server
    socket = Socket.new(client, 1, path_pairs("/cable?idle"))

    assert_equal [Decoder::PING_FRAME, ""], socket.next_event
    socket.send_frame(WS::PONG, "")

    assert_equal [Decoder::PING_FRAME, ""], socket.next_event
    socket.send_frame(WS::TEXT, "x")

    assert_equal [Decoder::TEXT_MESSAGE, "echo x"], socket.next_event
    assert_equal 0, @server.counters.event("timeout.tunnel")
  end

  def test_silence_after_the_ping_closes_the_tunnel
    start_server
    socket = Socket.new(client, 1, path_pairs("/cable?idle"))
    @app.seen.pop

    assert_equal [Decoder::PING_FRAME, ""], socket.next_event
    assert_equal [:close, 1001, "TIMEOUT-TUNNEL"], socket.next_event
    assert_nil socket.next_event
    assert_equal "1001 TIMEOUT-TUNNEL", @app.seen.pop
    20.times { break if @server.counters.event("timeout.tunnel") > 0; sleep(0.01) }
    assert_equal 1, @server.counters.event("timeout.tunnel")
  end

  def test_timeouts_of_the_config
    start_server do |config|
      config.tunnel_idle_timeout = 0.1
      config.tunnel_pong_timeout = 0.1
      config.tunnel_close_timeout = 0.1
    end
    socket = Socket.new(client, 1)

    assert_equal [Decoder::PING_FRAME, ""], socket.next_event
    assert_equal [:close, 1001, "TIMEOUT-TUNNEL"], socket.next_event
    assert_equal [30.0, 10.0, 5.0], Tana::Server::Config.new.then { |config| [config.tunnel_idle_timeout, config.tunnel_pong_timeout, config.tunnel_close_timeout] }
  end

  def test_close_does_not_wait_past_the_close_timeout
    start_server
    socket = Socket.new(client, 1, path_pairs("/cable?close"))
    socket.send_frame(WS::TEXT, "leave")

    assert_equal [:close, 1000, ""], socket.next_event
    assert_nil socket.next_event
    assert_predicate socket, :ended?
  end

  # permessage-deflate (RFC 7692) with the offer of Chrome.
  def test_compressed_messages
    start_server
    pairs = path_pairs("/cable?deflate") + [["sec-websocket-extensions", "permessage-deflate; client_max_window_bits"]]
    socket = Socket.new(client, 1, pairs)
    extension = Tana::WebSocket::Deflate.negotiate("permessage-deflate")

    assert_equal 200, socket.response.status
    assert_equal "permessage-deflate; server_no_context_takeover; client_no_context_takeover", socket.response.fields["sec-websocket-extensions"]
    text = "café au lait " * 1000
    frame = WS.append_masked("".b, WS::TEXT, extension.deflate(text), true, KEY)
    frame.setbyte(0, frame.getbyte(0) | 0x40)
    socket.send_raw(frame)
    socket.compression = true
    event, payload = socket.next_event

    assert_equal Decoder::TEXT_MESSAGE, event
    assert socket.compressed?
    assert_equal "echo #{text}", extension.inflate(payload, 100_000).force_encoding(Encoding::UTF_8)
    socket.send_frame(WS::TEXT, "plain")

    assert_equal [Decoder::TEXT_MESSAGE, "echo plain"], socket.next_event
    refute socket.compressed?
  end

  def test_no_compression_without_an_extension
    start_server
    pairs = CONNECT + [["sec-websocket-extensions", "permessage-deflate; client_max_window_bits"]]
    socket = Socket.new(client, 1, pairs)

    assert_equal 200, socket.response.status
    assert_nil socket.response.fields["sec-websocket-extensions"]
    socket.send_frame(WS::TEXT, "x" * 1000)

    assert_equal [Decoder::TEXT_MESSAGE, "echo #{"x" * 1000}"], socket.next_event
  end

  # A client that reads gets each message of enqueue in order.
  def test_enqueue_to_a_client_that_reads
    start_server
    socket = Socket.new(client, 1, path_pairs("/feed"))
    50.times do |i|
      event, payload = socket.next_event

      assert_equal Decoder::TEXT_MESSAGE, event
      assert payload.start_with?("#{i} x"), "message #{i}"
    end
    socket.send_frame(WS::CLOSE, "\x03\xe8".b)

    assert_equal [:close, 1000, ""], socket.next_event
    assert_equal "1000 ", @app.seen.pop
    assert_equal 0, @server.counters.event("tunnel.slow").to_i
  end

  # A client that does not read: the send window of the stream fills,
  # enqueue holds bytes up to the bound, and the connection is closed
  # as a slow consumer. Another client on the server is not held up.
  def test_slow_consumer_is_closed_at_the_bound
    start_server { |config| config.tunnel_max_pending_bytes = 100_000 }
    slow = client
    Socket.new(slow, 1, path_pairs("/feed"))

    assert_equal "1008 WEBSOCKET-SLOW-CONSUMER", @app.seen.pop(timeout: 5)
    assert_equal 1, @server.counters.event("tunnel.slow")
    other = Socket.new(client, 1, path_pairs("/feed"))

    assert_equal Decoder::TEXT_MESSAGE, other.next_event[0]
  end

  # The send window is open and the socket is slow: the output of the
  # connection passes the high water mark, enqueue holds bytes, and
  # they go out when the writer has emptied the output.
  def test_enqueue_drains_after_the_output_falls_below_high_water
    start_server do |config|
      config.output_high_water = 20_000
      config.send_buffer_size = 0
    end
    one = Tana::Client.unix(@path, timeout: 10.0)
    one.start(16_777_216)
    @clients << one
    socket = Socket.new(one, 1, path_pairs("/feed"))
    # The client reads nothing for a while, so the socket fills.
    sleep 0.5
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    50.times do |i|
      event, payload = socket.next_event

      assert_equal Decoder::TEXT_MESSAGE, event
      assert payload.start_with?("#{i} x"), "message #{i}"
    end
    # Well before the idle timeout of the tunnel, which also drains.
    assert_operator Process.clock_gettime(Process::CLOCK_MONOTONIC) - started, :<, 5.0
    assert_equal 0, @server.counters.event("tunnel.slow").to_i
  end

  def test_tunnel_limit
    start_server { |config| config.max_tunnels = 1 }
    connection = client
    first = Socket.new(connection, 1)
    second = Socket.new(connection, 3)

    assert_equal 200, first.response.status
    assert_equal 503, second.response.status
    assert_nil second.response.fields["retry-after"]
    assert_equal 1, @server.counters.event("refused.tunnel")
    first.send_frame(WS::CLOSE, "")

    assert_equal [:close, WS::NO_STATUS, ""], first.next_event
    first.read_to_end
    20.times { break if @app.seen.size >= 2; sleep(0.01) }
    third = Socket.new(connection, 5)

    assert_equal 200, third.response.status
  end

  def test_a_tunnel_does_not_use_a_pool_slot
    start_server { |config| config.max_threads = 1 }
    connection = client
    socket = Socket.new(connection, 1)

    3.times { assert_equal "hello", connection.request("GET", "/").body }
    socket.send_frame(WS::TEXT, "x")

    assert_equal [Decoder::TEXT_MESSAGE, "echo x"], socket.next_event
  end

  def test_other_protocol_is_left_to_the_app
    start_server
    pairs = CONNECT.map { |name, value| name == ":path" ? [name, "/"] : [name, value] }
    socket = Socket.new(client, 1, pairs)

    assert_equal 200, socket.response.status
    socket.read_to_end

    assert_equal "hello", socket.response.body
  end

  def test_tunnel_has_no_body_rate_deadline
    start_server
    socket = Socket.new(client, 1)
    assert_equal 200, socket.response.status
    session = @server.instance_variable_get(:@sessions).values.first
    session.instance_variable_get(:@mutex).synchronize do
      tunnel = session.instance_variable_get(:@transports).fetch(1)
      tunnel.rate_mark = 0.0
      assert_operator session.send(:next_deadline), :>, @server.config.body_rate_period
    end
  end
end
