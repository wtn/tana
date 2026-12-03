require "test_helper"
require "tana/testing/transport"
require "tana/websocket/deflate"

class TestWebSocketConnection < Minitest::Test
  include TanaTest

  WS = Tana::WebSocket
  KEY = "\x37\xfa\x21\x3d".b.freeze
  CONNECT = [[":protocol", "websocket"], ["sec-websocket-version", "13"]].freeze

  def frame(opcode, payload, fin: true)
    WS.append_masked(binary(""), opcode, payload, fin, KEY)
  end

  def close_frame(code, reason = "")
    frame(WS::CLOSE, [code].pack("n") + reason.b)
  end

  # Accepts a WebSocket over a transport that supplies the chunks.
  def accept(chunks, max: 1_048_576)
    @transport = Tana::Testing::Transport.new(chunks)
    @request = Tana::Testing.request(@transport, "CONNECT", "/cable", CONNECT)
    @response = Tana::Response.new(@transport, false)
    @response.accept_websocket(@request, nil, max)
  end

  # [opcode, payload] of each frame the server sent.
  def sent
    decoder = WS::Decoder.new(1_048_576, false)
    decoder.feed(@transport.body)
    out = []
    while (event = decoder.next_event) != WS::Decoder::NONE
      out << (event == WS::Decoder::CLOSE_FRAME ? [:close, decoder.close_code, decoder.payload] : [event, decoder.payload])
    end
    out
  end

  def test_append_sends_one_text_message_per_call
    socket = accept([close_frame(1000)])
    assert_same socket, socket << "café" << ""
    assert_rule("WEBSOCKET-UTF8") { socket << "\xff".b }
    assert_equal [[WS::Decoder::TEXT_MESSAGE, "café"], [WS::Decoder::TEXT_MESSAGE, ""]], sent
    socket.close
    assert_rule("WEBSOCKET-CLOSED") { socket << "late" }
  end

  def test_flush_sends_remaining_bytes_once
    socket = accept([])
    @transport.window = 3
    assert socket.enqueue("first")
    assert socket.enqueue("second")
    assert_equal 3, @transport.body.bytesize
    assert_same socket, socket.flush
    assert_same socket, socket.flush
    assert_equal [[WS::Decoder::TEXT_MESSAGE, "first"], [WS::Decoder::TEXT_MESSAGE, "second"]], sent
  end

  def test_ping_during_close
    [:close, :shutdown].each do |method|
      socket = accept([frame(WS::PING, "test"), close_frame(1000)])
      socket.public_send(method)
      assert_nil socket.read
      assert_predicate socket, :closed?
      assert_predicate @transport, :ended?
      assert_equal [[:close, 1000, ""]], sent
    end
  end

  def test_utf8_close_reason
    ["café", "é" * 100, ("é" * 100).b].each do |reason|
      socket = accept([close_frame(1000)])
      socket.close(1000, reason)
      assert_equal [[:close, 1000, reason.bytesize > 123 ? "é" * 61 : reason]], sent
    end
  end

  def test_invalid_outbound_messages_leave_the_socket_open
    socket = accept([close_frame(1000)])
    assert_rule("WEBSOCKET-CLOSE") { socket.close(1006) }
    assert_rule("WEBSOCKET-UTF8") { socket.shutdown(1000, "\xff".b) }
    assert_rule("WEBSOCKET-UTF8") { socket.write("\xff".b) }
    assert_rule("WEBSOCKET-UTF8") { socket.enqueue("\xff".b) }
    socket.close
    assert_equal [[:close, 1000, ""]], sent
  end

  def test_accept
    socket = accept([])

    assert_predicate @request, :websocket?
    assert_equal 200, @transport.status
    refute_predicate @transport, :ended?
    assert_predicate @response, :head_sent?
    assert_predicate @response, :finished?
    assert_same socket, @response.websocket
    refute_predicate socket, :closed?
  end

  def connect(fields = CONNECT)
    @transport = Tana::Testing::Transport.new([])
    @request = Tana::Testing.request(@transport, "CONNECT", "/cable", fields)
    @response = Tana::Response.new(@transport, false)
  end

  def test_accept_with_a_subprotocol
    connect(CONNECT + [["sec-websocket-protocol", "chat, superchat"]])

    assert_equal ["chat", "superchat"], @request.websocket_protocols
    @response.accept_websocket(@request, "superchat")

    assert_equal "superchat", @transport["sec-websocket-protocol"]
    assert_nil @transport["content-length"]
  end

  def test_accept_with_no_subprotocol_selected
    connect(CONNECT + [["sec-websocket-protocol", "chat"]])
    @response.accept_websocket(@request)

    assert_equal 200, @transport.status
    assert_nil @transport["sec-websocket-protocol"]
  end

  def test_accept_with_a_subprotocol_the_client_did_not_offer
    connect(CONNECT + [["sec-websocket-protocol", "chat"]])
    assert_rule("RESPONSE-WEBSOCKET-PROTOCOL") { @response.accept_websocket(@request, "other") }
    connect
    assert_rule("RESPONSE-WEBSOCKET-PROTOCOL") { @response.accept_websocket(@request, "chat") }

    assert_equal 0, @transport.status
  end

  def test_websocket_protocols
    {
      "chat" => ["chat"], "chat,superchat" => ["chat", "superchat"], " a.b ,\tc-d " => ["a.b", "c-d"], "v1.2+json" => ["v1.2+json"],
    }.each do |value, protocols|
      connect(CONNECT + [["sec-websocket-protocol", value]])

      assert_equal protocols, @request.websocket_protocols, value
    end
    connect

    assert_equal [], @request.websocket_protocols
    ["chat,", ",chat", "a,,b", "a b", "\"chat\"", "a;b", "é"].each do |value|
      connect(CONNECT + [["sec-websocket-protocol", value]])
      assert_rule("WEBSOCKET-PROTOCOL") { @request.websocket_protocols }
    end
  end

  # RFC 6455 4.2.2.
  def test_accept_checks_the_version
    [[[":protocol", "websocket"]], [[":protocol", "websocket"], ["sec-websocket-version", "8"]],
     [[":protocol", "websocket"], ["sec-websocket-version", "13, 8"]]].each do |fields|
      connect(fields)

      assert_predicate @request, :websocket?
      assert_rule("WEBSOCKET-VERSION") { @response.accept_websocket(@request) }
      assert_equal 0, @transport.status
    end
  end

  def test_accept_errors
    connect
    @response["content-length"] = "0"
    assert_rule("RESPONSE-WEBSOCKET-FIELD") { @response.accept_websocket(@request) }
    connect
    @response.accept_websocket(@request)
    assert_rule("RESPONSE-HEAD-SENT") { @response.accept_websocket(@request) }
  end

  def test_websocket_predicate
    transport = Tana::Testing::Transport.new([])

    refute_predicate Tana::Testing.request(transport, "GET", "/cable"), :websocket?
    refute_predicate Tana::Testing.request(transport, "CONNECT", "/cable", [[":protocol", "other"]]), :websocket?
  end

  def test_read_messages
    socket = accept([frame(WS::TEXT, "café"), frame(WS::BINARY, "\x00\xff".b) + frame(WS::TEXT, "Hel", fin: false), frame(WS::CONTINUATION, "lo")])

    assert_equal "café", socket.read
    assert_predicate socket, :text?
    assert_equal "\x00\xff".b, socket.read
    refute_predicate socket, :text?
    assert_equal "Hello", socket.read
    assert_predicate socket, :text?
  end

  def test_write
    socket = accept([])
    socket.write("café")
    socket.write_binary("\x00\xff".b)
    socket.ping("p")

    assert_equal [[WS::Decoder::TEXT_MESSAGE, "café"], [WS::Decoder::BINARY_MESSAGE, "\x00\xff".b], [WS::Decoder::PING_FRAME, "p"]], sent
    assert_rule("WEBSOCKET-CONTROL-LENGTH") { socket.ping("x" * 126) }
  end

  def test_ping_is_answered_with_a_pong
    socket = accept([frame(WS::PING, "abc") + frame(WS::PONG, "ignored") + frame(WS::TEXT, "x")])

    assert_equal "x", socket.read
    assert_equal [[WS::Decoder::PONG_FRAME, "abc"]], sent
  end

  # RFC 6455 5.5.1: a Close frame is answered with a Close frame.
  def test_close_from_the_peer
    socket = accept([frame(WS::TEXT, "x"), close_frame(1001, "bye")])

    assert_equal "x", socket.read
    assert_nil socket.read
    assert_predicate socket, :closed?
    assert_equal 1001, socket.close_code
    assert_equal "bye", socket.close_reason
    assert_nil socket.error
    assert_equal [[:close, 1001, ""]], sent
    assert_predicate @transport, :ended?
    assert_nil socket.read
  end

  def test_close_from_the_peer_with_no_code
    socket = accept([frame(WS::CLOSE, "")])

    assert_nil socket.read
    assert_equal WS::NO_STATUS, socket.close_code
    assert_equal hex("88 00"), @transport.body
  end

  def test_close_from_the_app
    socket = accept([frame(WS::TEXT, "late"), close_frame(1000)])
    socket.close(1000, "done")

    assert_predicate socket, :closed?
    assert_equal 1000, socket.close_code
    assert_equal [[:close, 1000, "done"]], sent
    assert_predicate @transport, :ended?
    socket.close
  end

  def test_write_after_close
    socket = accept([close_frame(1000)])
    socket.close

    assert_rule("WEBSOCKET-CLOSED") { socket.write("x") }
  end

  def test_stream_end_with_no_close_frame
    socket = accept([frame(WS::TEXT, "x")])

    assert_equal "x", socket.read
    assert_nil socket.read
    assert_predicate socket, :closed?
    assert_equal WS::ABNORMAL, socket.close_code
    assert_predicate @transport, :ended?
    assert_equal "", @transport.body
  end

  def test_protocol_error_closes_with_the_code_of_the_rule
    {
      WS.append(binary(""), WS::TEXT, "x", true) => ["WEBSOCKET-MASK", 1002],
      frame(WS::TEXT, "\xed".b, fin: false) + frame(WS::CONTINUATION, "\xa0".b, fin: false) => ["WEBSOCKET-UTF8", 1007],
      frame(WS::TEXT, "\xff".b) => ["WEBSOCKET-UTF8", 1007],
      frame(WS::BINARY, "x" * 11) => ["WEBSOCKET-MESSAGE-LENGTH", 1009],
      frame(WS::CONTINUATION, "x") => ["WEBSOCKET-CONTINUATION", 1002],
    }.each do |bytes, (rule, code)|
      socket = accept([frame(WS::TEXT, "ok"), bytes], max: 10)

      assert_equal "ok", socket.read
      assert_nil socket.read
      assert_equal rule, socket.error
      assert_equal code, socket.close_code
      assert_equal [[:close, code, rule]], sent
      assert_predicate @transport, :ended?
    end
  end

  def test_default_timeouts
    socket = accept([])

    assert_equal [30.0, 10.0, 5.0], [socket.idle_timeout, socket.pong_timeout, socket.close_timeout]
  end

  # A Ping after the idle timeout, and the message that follows.
  def test_ping_after_silence
    socket = accept([frame(WS::TEXT, "a"), frame(WS::PONG, "") + frame(WS::TEXT, "b")])
    @transport.stall(1, 1)

    assert_equal "a", socket.read
    assert_equal "b", socket.read
    assert_equal [[WS::Decoder::PING_FRAME, ""]], sent
    assert_equal [30.0], @transport.waits
    assert_nil socket.error
  end

  def test_no_bytes_after_the_ping_closes_the_connection
    socket = accept([frame(WS::TEXT, "a"), frame(WS::TEXT, "late")])
    socket.idle_timeout = 2.0
    socket.pong_timeout = 1.0
    @transport.stall(1, 2)

    assert_equal "a", socket.read
    assert_nil socket.read
    assert_equal "TIMEOUT-TUNNEL", socket.error
    assert_equal 1001, socket.close_code
    assert_predicate socket, :closed?
    assert_equal [[WS::Decoder::PING_FRAME, ""], [:close, 1001, "TIMEOUT-TUNNEL"]], sent
    assert_equal [2.0, 1.0], @transport.waits
    assert_predicate @transport, :ended?
  end

  def test_idle_timeout_of_zero_sends_no_ping
    socket = accept([frame(WS::TEXT, "a")])
    socket.idle_timeout = 0.0
    @transport.stall(0, 5)

    assert_equal "a", socket.read
    assert_equal [], sent
    assert_equal [], @transport.waits
  end

  # close waits close_timeout seconds for the Close frame of the peer.
  def test_close_with_no_answer
    socket = accept([frame(WS::TEXT, "never read")])
    @transport.stall(0, 1)
    socket.close(1000, "bye")

    assert_predicate socket, :closed?
    assert_equal [[:close, 1000, "bye"]], sent
    assert_equal [5.0], @transport.waits
    assert_equal WS::ABNORMAL, socket.close_code
    assert_predicate @transport, :ended?
  end

  def test_reset_stream
    socket = accept([frame(WS::TEXT, "x")])

    assert_equal "x", socket.read
    @transport.cancel

    assert_nil socket.read
    assert_predicate socket, :closed?
    assert_equal WS::ABNORMAL, socket.close_code
    socket.close
  end
  # enqueue with send window: the frame goes out on the calling thread.
  def test_enqueue_with_window
    socket = accept([])

    assert socket.enqueue("one")
    assert socket.enqueue_binary("\x00\xff".b)
    assert_equal [[WS::Decoder::TEXT_MESSAGE, "one"], [WS::Decoder::BINARY_MESSAGE, "\x00\xff".b]], sent
    assert_equal 1, @transport.wait(1.0)
  end

  # With no window the frames are held, the transport is woken, and
  # the thread that reads sends them when the window opens.
  def test_enqueue_holds_what_the_window_does_not_take
    socket = accept([frame(WS::TEXT, "from the peer")])
    assert_equal 0, socket.pending_bytes
    @transport.window = 4
    assert socket.enqueue("first message")
    assert_equal 11, socket.pending_bytes
    assert socket.enqueue("second")
    assert_equal 19, socket.pending_bytes

    assert_equal 4, @transport.body.bytesize
    assert_equal 2, @transport.wait(1.0)
    @transport.window = 1000

    assert_equal "from the peer", socket.read
    assert_equal 0, socket.pending_bytes
    assert_equal [[WS::Decoder::TEXT_MESSAGE, "first message"], [WS::Decoder::TEXT_MESSAGE, "second"]], sent
  end

  # A Pong goes behind the held bytes, so it does not land inside a
  # frame that is partly sent, and the reading thread does not wait.
  def test_control_frames_go_behind_the_held_bytes
    socket = accept([frame(WS::PING, "p") + frame(WS::TEXT, "x")])
    @transport.window = 3
    assert socket.enqueue("held message")

    assert_equal "x", socket.read
    assert_equal 3, @transport.body.bytesize
    @transport.window = 1000
    socket.enqueue("after")
    # The reading thread sends the held bytes before it waits again.
    assert_nil socket.read

    assert_equal [[WS::Decoder::TEXT_MESSAGE, "held message"], [WS::Decoder::PONG_FRAME, "p"], [WS::Decoder::TEXT_MESSAGE, "after"]], sent
  end

  def test_write_after_enqueue_sends_the_held_bytes_first
    socket = accept([])
    @transport.window = 0
    assert socket.enqueue("held")
    socket.write("written")

    assert_equal [[WS::Decoder::TEXT_MESSAGE, "held"], [WS::Decoder::TEXT_MESSAGE, "written"]], sent
  end

  def test_enqueue_retries_a_reopened_window_before_closing
    socket = accept([])
    socket.max_pending_bytes = 10
    @transport.window = 3
    assert socket.enqueue("first")
    @transport.window = 6
    assert socket.enqueue("second")
    assert_equal 9, @transport.body.bytesize
    @transport.window = 100
    socket.flush
    assert_equal [[WS::Decoder::TEXT_MESSAGE, "first"], [WS::Decoder::TEXT_MESSAGE, "second"]], sent
    refute_predicate socket, :closed?
  end

  # A peer more than max_pending_bytes behind, with no frame partly
  # sent and window for the Close frame: Close 1008, then the end.
  def test_slow_consumer_gets_a_close_frame
    socket = accept([frame(WS::TEXT, "never read")])
    socket.max_pending_bytes = 50
    @transport.window = 0

    assert socket.enqueue("x" * 40)
    refute socket.enqueue("y" * 40)
    refute socket.enqueue("z")
    assert_same socket, socket.flush
    assert_empty @transport.body
    @transport.window = 1000

    assert_nil socket.read
    assert_equal ["WEBSOCKET-SLOW-CONSUMER", 1008], [socket.error, socket.close_code]
    assert_predicate socket, :closed?
    assert_equal [[:close, 1008, "SLOW-CONSUMER"]], sent
    assert_predicate @transport, :ended?
    assert_equal(-1, @transport.reset_code)
  end

  # With no window for the Close frame, or with a frame partly sent,
  # the stream is reset.
  def test_slow_consumer_with_no_window_is_reset
    socket = accept([])
    socket.max_pending_bytes = 50
    @transport.window = 0
    socket.enqueue("x" * 60)

    assert_nil socket.read
    assert_equal "WEBSOCKET-SLOW-CONSUMER", socket.error
    assert_equal 8, @transport.reset_code
    assert_equal "", @transport.body
  end

  def test_slow_consumer_with_a_frame_partly_sent_is_reset
    socket = accept([])
    socket.max_pending_bytes = 50
    @transport.window = 5
    socket.enqueue("x" * 80)
    @transport.window = 1000

    assert_nil socket.read
    assert_equal 8, @transport.reset_code
    assert_equal 5, @transport.body.bytesize
  end

  def test_enqueue_after_the_close
    socket = accept([close_frame(1000)])

    assert_nil socket.read
    refute socket.enqueue("late")
  end

  # The Close frame of the peer is answered behind the held bytes; what
  # the window does not take at the end is dropped with a reset.
  def test_close_with_held_bytes
    socket = accept([close_frame(1000)])
    @transport.window = 2
    socket.enqueue("held")

    assert_nil socket.read
    assert_equal 1000, socket.close_code
    assert_equal 8, @transport.reset_code
    socket = accept([close_frame(1000)])
    @transport.window = 2
    socket.enqueue("held")
    @transport.window = 1000

    assert_nil socket.read
    assert_equal [[WS::Decoder::TEXT_MESSAGE, "held"], [:close, 1000, ""]], sent
    assert_equal(-1, @transport.reset_code)
  end

  def test_enqueue_with_no_idle_timeout_still_drains
    socket = accept([frame(WS::TEXT, "x")])
    socket.idle_timeout = 0.0
    @transport.window = 0
    socket.enqueue("held")
    @transport.window = 1000

    assert_equal "x", socket.read
    assert_equal [[WS::Decoder::TEXT_MESSAGE, "held"]], sent
  end

  def test_closes_zlib_streams_on_cancelled_transport
    ext = Tana::WebSocket::Deflate.negotiate("permessage-deflate")
    cancelled_tr = Object.new
    def cancelled_tr.read = raise(Tana::Error.new("STREAM-CANCELLED", "closed"))
    def cancelled_tr.wait(_) = 1
    def cancelled_tr.send_some(_, _) = 0
    def cancelled_tr.send_data(_, _) = nil
    def cancelled_tr.reset(_) = nil
    def cancelled_tr.cancelled? = true
    def cancelled_tr.deferred_send? = false

    ws = Tana::WebSocket::Connection.new(cancelled_tr, 1024, ext)
    ws.close
    inflater = ext.instance_variable_get(:@inflater)
    deflater = ext.instance_variable_get(:@deflater)
    assert(inflater.nil? || inflater.closed?, "Zlib::Inflate leaked open after STREAM-CANCELLED + ws.close")
    assert(deflater.nil? || deflater.closed?, "Zlib::Deflate leaked open after STREAM-CANCELLED + ws.close")
  ensure
    ext&.close
  end

  def test_closes_zlib_streams_on_failed_accept_websocket
    ext = Tana::WebSocket::Deflate.negotiate("permessage-deflate")
    connect([[":protocol", "websocket"], ["sec-websocket-version", "8"]])
    assert_rule("WEBSOCKET-VERSION") { @response.accept_websocket(@request, nil, 1024, ext) }
    inflater = ext.instance_variable_get(:@inflater)
    deflater = ext.instance_variable_get(:@deflater)
    assert(inflater.nil? || inflater.closed?, "Zlib::Inflate leaked open after failed accept_websocket")
    assert(deflater.nil? || deflater.closed?, "Zlib::Deflate leaked open after failed accept_websocket")
  ensure
    ext&.close
  end
end
