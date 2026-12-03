require "support/connection_helper"

# Protocol errors fed as bytes: connection errors, stream errors,
# refused requests, limits and deadlines.
class TestConnectionErrors < Minitest::Test
  include ConnectionTest

  def assert_connection_error(peer, code, rule)
    assert peer.connection.closed?, "the connection is open"
    assert_equal code, peer.goaway[1]
    assert_equal [:close, 0, code, rule], peer.events.last
  end

  def assert_stream_error(peer, stream_id, code, rule = nil)
    refute peer.connection.closed?, "the connection is closed"
    assert_equal [stream_id, code], peer.resets.last
    assert_equal rule, peer.events.last[3] if rule
  end

  # The head of a refusal: the status, and the rule id as the body.
  def refusal(status, rule)
    [[":status", status.to_s], ["content-type", "text/plain"], ["content-length", (rule.bytesize + 1).to_s]]
  end

  # RFC 9113 3.4
  def test_preface
    peer = Peer.new
    peer.connection.start(peer.now)
    peer.feed("GET / HTTP/1.1\r\n")
    assert_connection_error(peer, Frame::PROTOCOL_ERROR, "CONNECTION-PREFACE")

    peer = Peer.new
    peer.connection.start(peer.now)
    peer.feed("PRI * HTTP/2.0\r\n\r\nSM\r\n\r")
    refute peer.connection.closed?
    peer.feed("X")
    assert_connection_error(peer, Frame::PROTOCOL_ERROR, "CONNECTION-PREFACE")

    peer = Peer.new
    peer.connection.start(peer.now)
    peer.feed(Frame::PREFACE + peer.frame_bytes(Frame::PING, 0, 0, "12345678"))
    assert_connection_error(peer, Frame::PROTOCOL_ERROR, "CONNECTION-PREFACE")

    peer = Peer.new
    peer.connection.start(peer.now)
    peer.feed(Frame::PREFACE + peer.frame_bytes(Frame::SETTINGS, Frame::FLAG_ACK, 0, ""))
    assert_connection_error(peer, Frame::PROTOCOL_ERROR, "CONNECTION-PREFACE")
  end

  def test_no_input_is_taken_after_a_connection_error
    peer = started
    peer.frame(Frame::PING, 0, 1, "12345678")
    count = peer.frames.length
    peer.headers(1, GET)

    assert_connection_error(peer, Frame::PROTOCOL_ERROR, "FRAME-STREAM-NONZERO")
    assert_equal count, peer.frames.length
    assert_equal 0, peer.connection.stream_count
  end

  # RFC 9113 4.2 and section 6
  def test_frame_errors
    cases = [
      [Frame::DATA, 0, 0, "x", Frame::PROTOCOL_ERROR, "FRAME-STREAM-ZERO"],
      [Frame::HEADERS, 4, 0, "\x82", Frame::PROTOCOL_ERROR, "FRAME-STREAM-ZERO"],
      [Frame::RST_STREAM, 0, 1, "\0\0\0", Frame::FRAME_SIZE_ERROR, "FRAME-RST-STREAM-SIZE"],
      [Frame::SETTINGS, 0, 0, "\0\0\0", Frame::FRAME_SIZE_ERROR, "FRAME-SETTINGS-SIZE"],
      [Frame::SETTINGS, 1, 0, "\0\0\0\0\0\0", Frame::FRAME_SIZE_ERROR, "FRAME-SETTINGS-ACK-SIZE"],
      [Frame::SETTINGS, 0, 0, [2, 2].pack("nN"), Frame::PROTOCOL_ERROR, "SETTINGS-ENABLE-PUSH"],
      [Frame::SETTINGS, 0, 0, [4, 0x80000000].pack("nN"), Frame::FLOW_CONTROL_ERROR, "SETTINGS-INITIAL-WINDOW-SIZE"],
      [Frame::SETTINGS, 0, 0, [5, 100].pack("nN"), Frame::PROTOCOL_ERROR, "SETTINGS-MAX-FRAME-SIZE"],
      [Frame::PING, 0, 0, "1234567", Frame::FRAME_SIZE_ERROR, "FRAME-PING-SIZE"],
      [Frame::GOAWAY, 0, 0, "\0\0\0\0", Frame::FRAME_SIZE_ERROR, "FRAME-GOAWAY-SIZE"],
      [Frame::WINDOW_UPDATE, 0, 0, "\0\0\0", Frame::FRAME_SIZE_ERROR, "FRAME-WINDOW-UPDATE-SIZE"],
      [Frame::WINDOW_UPDATE, 0, 0, "\0\0\0\0", Frame::PROTOCOL_ERROR, "FRAME-WINDOW-UPDATE-ZERO"],
      [Frame::DATA, Frame::FLAG_PADDED, 1, "\x05ab", Frame::PROTOCOL_ERROR, "FRAME-PADDING"],
      [Frame::HEADERS, 0x24, 1, "\0\0", Frame::FRAME_SIZE_ERROR, "FRAME-SHORT"],
      [Frame::PUSH_PROMISE, 4, 1, "\0\0\0\2\x82", Frame::PROTOCOL_ERROR, "CONNECTION-PUSH-PROMISE"],
      [Frame::CONTINUATION, 4, 1, "\x82", Frame::PROTOCOL_ERROR, "CONNECTION-CONTINUATION"],
      [Frame::DATA, 0, 1, "x" * 16_385, Frame::FRAME_SIZE_ERROR, "FRAME-SIZE-LIMIT"],
    ]
    cases.each do |type, flags, stream_id, payload, code, rule|
      peer = started
      peer.frame(type, flags, stream_id, payload)

      assert_connection_error(peer, code, rule)
    end
  end

  def test_malformed_priority_on_idle_stream
    peer = started
    peer.frame(Frame::PRIORITY, 0, 7, "1234")
    assert_empty peer.resets
    assert_connection_error(peer, Frame::FRAME_SIZE_ERROR, "FRAME-PRIORITY-SIZE")
  end

  def test_lower_receive_window_applies_after_ack
    peer = Peer.new(initial_window_size: 2)
    peer.connection.start(100.0)
    peer.feed(Frame::PREFACE + peer.frame_bytes(Frame::SETTINGS, 0, 0, ""))
    peer.headers(1, POST, end_stream: false)
    peer.data(1, "123")
    assert_empty peer.resets
    peer.frame(Frame::SETTINGS, Frame::FLAG_ACK, 0, "")
    assert_equal(-1, peer.connection.stream(1).recv_window)
    peer.data(1, "x")
    assert_stream_error(peer, 1, Frame::FLOW_CONTROL_ERROR, "FLOW-STREAM-WINDOW")
  end

  def test_frame_errors_with_stream_scope
    peer = started
    peer.headers(1, POST, end_stream: false)
    peer.headers(3, POST, end_stream: false)
    peer.frame(Frame::PRIORITY, 0, 3, "\0\0\0\0")
    assert_stream_error(peer, 3, Frame::FRAME_SIZE_ERROR)
    assert_equal [:reset, 3], peer.event_names.last

    peer.frame(Frame::WINDOW_UPDATE, 0, 1, "\0\0\0\0")
    assert_stream_error(peer, 1, Frame::PROTOCOL_ERROR, "FRAME-WINDOW-UPDATE-ZERO")
    assert_equal [:reset, 1, Frame::PROTOCOL_ERROR, "FRAME-WINDOW-UPDATE-ZERO"], peer.events.last
    assert_nil peer.connection.stream(1)
  end

  # RFC 9113 4.3
  def test_compression_errors
    peer = started
    peer.frame(Frame::HEADERS, 5, 1, "\x80")
    assert_connection_error(peer, Frame::COMPRESSION_ERROR, "HPACK-INDEX-ZERO")

    peer = started
    peer.frame(Frame::HEADERS, 5, 1, "\x82\x20")
    assert_connection_error(peer, Frame::COMPRESSION_ERROR, "HPACK-UPDATE-POSITION")
  end

  # RFC 9113 4.3 and 6.10
  def test_field_block_in_continuation_frames
    peer = started
    block = peer.block(GET + [["x-long", "v" * 300]])
    peer.frame(Frame::HEADERS, Frame::FLAG_END_STREAM, 1, block.byteslice(0, 10))
    assert_equal 110.0, peer.connection.next_deadline
    peer.frame(Frame::CONTINUATION, 0, 1, block.byteslice(10, 100))
    assert_empty peer.events
    peer.frame(Frame::CONTINUATION, Frame::FLAG_END_HEADERS, 1, block.byteslice(110, block.bytesize - 110))

    assert_equal [[:headers, 1], [:end_stream, 1]], peer.event_names
    assert_equal "v" * 300, peer.connection.stream(1).fields["x-long"]
    assert_equal(-1.0, peer.connection.next_deadline)
  end

  def test_a_frame_inside_a_field_block
    [
      [Frame::PING, 0, 0, "12345678"], [Frame::CONTINUATION, 4, 3, ""], [Frame::HEADERS, 4, 3, "\x82"],
      [Frame::DATA, 0, 1, "x"], [0x4a, 0, 0, ""],
    ].each do |type, flags, stream_id, payload|
      peer = started
      peer.headers(1, GET, end_headers: false)
      peer.frame(type, flags, stream_id, payload)

      assert_connection_error(peer, Frame::PROTOCOL_ERROR, "CONNECTION-FIELD-BLOCK")
    end
  end

  # RFC 9113 5.1 and 5.1.1
  def test_stream_ids
    peer = started
    peer.headers(2, GET)
    assert_connection_error(peer, Frame::PROTOCOL_ERROR, "STREAM-ID")

    peer = started
    peer.headers(5, GET)
    peer.headers(3, GET)
    assert_connection_error(peer, Frame::PROTOCOL_ERROR, "STREAM-ID")

    peer = started
    peer.data(1, "x")
    assert_connection_error(peer, Frame::PROTOCOL_ERROR, "STREAM-IDLE")

    peer = started
    peer.rst_stream(1, Frame::CANCEL)
    assert_connection_error(peer, Frame::PROTOCOL_ERROR, "STREAM-IDLE")

    peer = started
    peer.window_update(1, 1)
    assert_connection_error(peer, Frame::PROTOCOL_ERROR, "STREAM-IDLE")

    peer = started
    peer.window_update(1, 0)
    assert_connection_error(peer, Frame::PROTOCOL_ERROR, "FRAME-WINDOW-UPDATE-ZERO")
  end

  # RFC 9113 5.1
  def test_frames_on_a_closed_stream
    peer = started
    peer.headers(1, GET)
    peer.data(1, "x")
    assert_stream_error(peer, 1, Frame::STREAM_CLOSED, "STREAM-CLOSED")

    peer = started
    peer.headers(1, GET)
    peer.headers(1, [["x-trailer", "1"]])
    assert_stream_error(peer, 1, Frame::STREAM_CLOSED, "STREAM-CLOSED")

    peer = started
    peer.headers(1, GET)
    peer.connection.send_head(1, 200, fields([]), true)
    peer.window_update(1, 1)
    peer.rst_stream(1, Frame::CANCEL)
    refute peer.connection.closed?
    peer.headers(1, GET)
    assert_connection_error(peer, Frame::STREAM_CLOSED, "STREAM-CLOSED")

    peer = started
    peer.headers(1, POST, end_stream: false)
    peer.rst_stream(1, Frame::CANCEL)
    peer.headers(1, [["x-trailer", "1"]])
    assert_stream_error(peer, 1, Frame::STREAM_CLOSED)
  end

  # RFC 9113 6.9
  def test_flow_control_errors
    peer = started(initial_window_size: 10)
    peer.headers(1, POST, end_stream: false)
    peer.data(1, "x" * 11)
    assert_stream_error(peer, 1, Frame::FLOW_CONTROL_ERROR, "FLOW-STREAM-WINDOW")

    peer = started(initial_window_size: 100_000, connection_window_size: 65_535)
    peer.headers(1, POST, end_stream: false)
    4.times { peer.data(1, "x" * 16_383) }
    refute peer.connection.closed?
    peer.data(1, "x" * 4)
    assert_connection_error(peer, Frame::FLOW_CONTROL_ERROR, "FLOW-CONNECTION-WINDOW")

    peer = started
    peer.window_update(0, 0x7fffffff)
    assert_connection_error(peer, Frame::FLOW_CONTROL_ERROR, "FLOW-WINDOW-OVERFLOW")

    peer = started
    peer.headers(1, GET)
    peer.window_update(1, 0x7fffffff)
    assert_stream_error(peer, 1, Frame::FLOW_CONTROL_ERROR, "FLOW-WINDOW-OVERFLOW")

    peer = started
    peer.headers(1, GET)
    peer.window_update(1, 0x7fffffff - 65_535)
    peer.frame(Frame::SETTINGS, 0, 0, [Frame::SETTINGS_INITIAL_WINDOW_SIZE, 65_536].pack("nN"))
    assert_connection_error(peer, Frame::FLOW_CONTROL_ERROR, "FLOW-WINDOW-OVERFLOW")
  end

  def test_data_on_a_reset_stream_returns_the_connection_window
    peer = started(initial_window_size: 65_535, connection_window_size: 65_535)
    peer.headers(1, POST, end_stream: false)
    peer.connection.reset(1, Frame::CANCEL)
    10.times { peer.data(1, "x" * 16_000) }

    refute peer.connection.closed?
    assert_equal 3, peer.sent(Frame::WINDOW_UPDATE).length
    assert_equal [0], peer.sent(Frame::WINDOW_UPDATE).map { |frame| frame[1] }.uniq
  end

  def test_unread_body_bytes_return_to_the_connection_window_when_the_stream_ends
    peer = started(initial_window_size: 65_535, connection_window_size: 65_535)
    peer.headers(1, POST, end_stream: false)
    3.times { peer.data(1, "x" * 16_000) }
    peer.connection.reset(1, Frame::CANCEL)

    assert_equal [[0, 0, [48_000].pack("N")]], peer.drain.sent(Frame::WINDOW_UPDATE)
  end

  # RFC 9113 8.1.1, 8.2 and 8.3: a malformed request gets a 400 with the
  # rule id, and then the stream error.
  def test_malformed_requests
    cases = [
      [GET + [["X-Upper", "1"]], "REQUEST-FIELD-NAME"],
      [GET + [["connection", "close"]], "REQUEST-CONNECTION-FIELD"],
      [GET + [["te", "gzip"]], "REQUEST-TE"],
      [GET + [["x-a", "a\nb"]], "REQUEST-FIELD-VALUE"],
      [GET + [["x-a", " a"]], "REQUEST-FIELD-WHITESPACE"],
      [GET + [[":path", "/"]], "FIELDS-PSEUDO-REPEATED"],
      [GET.take(3), "REQUEST-PSEUDO-MISSING"],
      [GET + [[":status", "200"]], "REQUEST-PSEUDO-UNKNOWN"],
      [[[":method", "GET"], [":scheme", "http"], ["accept", "*/*"], [":path", "/"]], "REQUEST-PSEUDO-ORDER"],
      [[[":method", "GET"], [":scheme", "http"], [":path", ""]], "REQUEST-PATH-EMPTY"],
    ]
    peer = started
    cases.each_with_index do |(pairs, rule), i|
      id = (i * 2) + 1
      peer.headers(id, pairs)

      assert_stream_error(peer, id, Frame::PROTOCOL_ERROR)
      assert_equal [:refused, id, 400, rule], peer.events.last
      assert_equal [id, refusal(400, rule)], peer.heads.last
      assert_equal [Frame::FLAG_END_STREAM, id, "#{rule}\n"], peer.sent(Frame::DATA).last
    end
    assert_equal cases.length, peer.resets.length
    assert_equal 0, peer.connection.stream_count

    peer.headers(21, GET + [["x-after", "ok"]])
    assert_equal "ok", peer.connection.stream(21).fields["x-after"]
  end

  # The narrower rules of Tana are answered with a 400.
  def test_refused_requests
    cases = [
      [GET + [["content-type", "a/b"], ["content-type", "c/d"]], "FIELDS-SINGLETON-REPEATED"],
      [GET + [["x_under", "1"]], "REQUEST-FIELD-UNDERSCORE"],
      [GET + [["content-length", "abc"]], "REQUEST-CONTENT-LENGTH"],
      [[[":method", "GET"], [":scheme", "http"], [":path", "relative"]], "REQUEST-PATH-FORM"],
    ]
    peer = started
    cases.each_with_index do |(pairs, rule), i|
      id = (i * 2) + 1
      peer.headers(id, pairs)

      assert_equal [id, refusal(400, rule)], peer.heads.last
      assert_equal [Frame::FLAG_END_STREAM, id, "#{rule}\n"], peer.sent(Frame::DATA).last
      assert_equal [:refused, id, 400, rule], peer.events.last
    end
    assert_empty peer.resets
    assert_equal 0, peer.connection.stream_count
    refute peer.connection.closed?
  end

  def test_origin_policy_on_the_wire
    peer = started
    peer.headers(1, GET + [["host", "other.example"]])
    assert_equal [1, refusal(400, "REQUEST-HOST-MISMATCH")], peer.heads.last
    assert_stream_error(peer, 1, Frame::PROTOCOL_ERROR)
    peer.headers(3, [[":method", "CONNECT"], [":authority", "example.com:443"]], end_stream: false)
    assert_equal [3, refusal(501, "REQUEST-CONNECT-PLAIN")], peer.heads.last
    assert_equal [3, Frame::NO_ERROR], peer.resets.last
    peer.headers(5, GET.take(3) + [[":path", "/\xff".b]])
    assert_equal [5, refusal(400, "REQUEST-PATH-FORM")], peer.heads.last
    peer.headers(7, GET + [["host", "EXAMPLE.com:80"]])
    assert_equal [:headers, 7], peer.event_names[-2]
  end

  def test_a_refused_request_with_a_body_is_reset_after_the_response
    peer = started
    peer.headers(1, POST + [["x_under", "1"]], end_stream: false)
    peer.data(1, "ignored")
    peer.data(1, "ignored", end_stream: true)

    assert_equal [[1, refusal(400, "REQUEST-FIELD-UNDERSCORE")]], peer.heads
    assert_equal [[1, Frame::NO_ERROR]], peer.resets
    assert_equal [[:refused, 1]], peer.event_names
  end

  # RFC 9113 10.5.1
  def test_a_header_list_above_the_limit_gets_a_431
    peer = started(max_header_list_size: 1000)
    peer.headers(1, GET + [["x-token", "indexed"], ["x-big", "v" * 990]])
    peer.headers(3, GET + [["x-token", "indexed"]])

    assert_equal [1, refusal(431, "HPACK-LIST-SIZE")], peer.heads[0]
    assert_equal [:refused, 1, 431, "HPACK-LIST-SIZE"], peer.events[0]
    assert_equal "indexed", peer.connection.stream(3).fields["x-token"]
  end

  # RFC 9113 8.1.1
  def test_content_length_against_the_data_frames
    peer = started
    peer.headers(1, POST + [["content-length", "3"]])
    assert_stream_error(peer, 1, Frame::PROTOCOL_ERROR)
    assert_equal [:refused, 1, 400, "REQUEST-CONTENT-LENGTH-MISMATCH"], peer.events.last

    peer.headers(3, POST + [["content-length", "3"]], end_stream: false)
    peer.data(3, "abcd")
    assert_stream_error(peer, 3, Frame::PROTOCOL_ERROR, "REQUEST-CONTENT-LENGTH-MISMATCH")

    peer.headers(5, POST + [["content-length", "3"]], end_stream: false)
    peer.data(5, "ab", end_stream: true)
    assert_stream_error(peer, 5, Frame::PROTOCOL_ERROR, "REQUEST-CONTENT-LENGTH-MISMATCH")

    peer.headers(7, POST + [["content-length", "3"]], end_stream: false)
    peer.data(7, "ab")
    peer.headers(7, [["x-trailer", "1"]])
    assert_stream_error(peer, 7, Frame::PROTOCOL_ERROR, "REQUEST-CONTENT-LENGTH-MISMATCH")

    peer.headers(9, POST + [["content-length", "3"]], end_stream: false)
    peer.data(9, "abc", end_stream: true)
    assert_equal [:end_stream, 9], peer.event_names.last
    peer.headers(11, POST + [["content-length", "0"]])
    assert_equal [:end_stream, 11], peer.event_names.last
  end

  def test_a_refusal_has_no_body_when_the_window_of_the_peer_is_too_small
    peer = started({ Frame::SETTINGS_INITIAL_WINDOW_SIZE => 5 })
    peer.headers(1, GET + [["x_under", "1"]])

    assert_equal [[1, [[":status", "400"]]]], peer.heads
    assert_empty peer.sent(Frame::DATA)
    assert_equal [Frame::FLAG_END_HEADERS | Frame::FLAG_END_STREAM], peer.sent(Frame::HEADERS).map(&:first)
  end

  def test_trailer_errors
    peer = started
    peer.headers(1, POST, end_stream: false)
    peer.headers(1, [["x-trailer", "1"]], end_stream: false)
    assert_stream_error(peer, 1, Frame::PROTOCOL_ERROR, "REQUEST-TRAILERS-OPEN")

    peer.headers(3, POST, end_stream: false)
    peer.headers(3, [[":path", "/"]])
    assert_stream_error(peer, 3, Frame::PROTOCOL_ERROR, "REQUEST-TRAILER-PSEUDO")
  end

  # RFC 9113 5.1.2
  def test_streams_above_the_concurrent_limit_are_refused
    peer = started(max_concurrent_streams: 2)
    peer.headers(1, GET)
    peer.headers(3, GET)
    peer.headers(5, GET + [["x-token", "indexed"]])

    assert_stream_error(peer, 5, Frame::REFUSED_STREAM)
    assert_equal [:refused, 5, 0, "LIMIT-CONCURRENT-STREAMS"], peer.events.last
    peer.connection.send_head(1, 200, fields([]), true)
    peer.headers(7, GET + [["x-token", "indexed"]])
    assert_equal "indexed", peer.connection.stream(7).fields["x-token"]
  end

  # Rapid reset: a client that opens and resets streams.
  def test_rapid_reset
    peer = started(reset_limit: 20)
    20.times do |i|
      peer.headers((i * 2) + 1, GET, end_stream: false)
      peer.rst_stream((i * 2) + 1, Frame::CANCEL)
    end
    refute peer.connection.closed?
    peer.headers(41, GET, end_stream: false)
    peer.rst_stream(41, Frame::CANCEL)

    assert_connection_error(peer, Frame::ENHANCE_YOUR_CALM, "LIMIT-RESETS")
  end

  def test_the_reset_count_starts_again_after_the_period
    peer = started(reset_limit: 2)
    4.times do |i|
      peer.now += 6.0
      peer.headers((i * 2) + 1, GET, end_stream: false)
      peer.rst_stream((i * 2) + 1, Frame::CANCEL)
    end

    refute peer.connection.closed?
  end

  # Frames that make the server send RST_STREAM.
  def test_stream_errors_caused_by_the_peer_are_limited
    peer = started(refusal_limit: 5)
    5.times { |i| peer.headers((i * 2) + 1, GET + [["connection", "close"]]) }
    refute peer.connection.closed?
    peer.headers(11, GET + [["x_under", "1"]])

    assert_connection_error(peer, Frame::ENHANCE_YOUR_CALM, "LIMIT-REFUSALS")
  end

  # MadeYouReset (CVE-2025-8671): valid HEADERS followed by a stream-scoped
  # protocol error (WINDOW_UPDATE increment 0) forces server RST_STREAM.
  def test_madeyoureset_stream_errors_are_limited
    peer = started(refusal_limit: 5)
    5.times do |i|
      id = (i * 2) + 1
      peer.headers(id, POST, end_stream: false)
      peer.frame(Frame::WINDOW_UPDATE, 0, id, [0].pack("N"))
    end
    refute peer.connection.closed?
    peer.headers(11, POST, end_stream: false)
    peer.frame(Frame::WINDOW_UPDATE, 0, 11, [0].pack("N"))

    assert_connection_error(peer, Frame::ENHANCE_YOUR_CALM, "LIMIT-REFUSALS")
  end

  # CONTINUATION frames with no end.
  def test_continuation_limits
    peer = started(max_continuation_frames: 3)
    peer.headers(1, GET, end_headers: false)
    3.times { peer.frame(Frame::CONTINUATION, 0, 1, "") }
    refute peer.connection.closed?
    peer.frame(Frame::CONTINUATION, 0, 1, "")
    assert_connection_error(peer, Frame::ENHANCE_YOUR_CALM, "LIMIT-CONTINUATION-FRAMES")

    peer = started(max_header_list_size: 1000)
    peer.headers(1, GET, end_headers: false)
    peer.frame(Frame::CONTINUATION, 0, 1, "\0" * 600)
    refute peer.connection.closed?
    peer.frame(Frame::CONTINUATION, 0, 1, "\0" * 600)
    assert_connection_error(peer, Frame::ENHANCE_YOUR_CALM, "LIMIT-FIELD-BLOCK")

    peer = started(max_header_list_size: 1000)
    peer.frame(Frame::HEADERS, 5, 1, "\0" * 1001)
    assert_connection_error(peer, Frame::ENHANCE_YOUR_CALM, "LIMIT-FIELD-BLOCK")
  end

  def test_ping_and_settings_floods
    peer = started(ping_limit: 10)
    10.times { peer.frame(Frame::PING, 0, 0, "12345678") }
    refute peer.connection.closed?
    peer.frame(Frame::PING, 0, 0, "12345678")
    assert_connection_error(peer, Frame::ENHANCE_YOUR_CALM, "LIMIT-PINGS")
    assert_equal 10, peer.sent(Frame::PING).length

    peer = started(settings_limit: 10)
    9.times { peer.frame(Frame::SETTINGS, 0, 0, "") }
    refute peer.connection.closed?
    peer.frame(Frame::SETTINGS, 0, 0, "")
    assert_connection_error(peer, Frame::ENHANCE_YOUR_CALM, "LIMIT-SETTINGS")
  end

  def test_empty_data_frames
    peer = started(empty_frame_limit: 10)
    peer.headers(1, POST, end_stream: false)
    10.times { peer.data(1, "") }
    refute peer.connection.closed?
    peer.data(1, "")

    assert_connection_error(peer, Frame::ENHANCE_YOUR_CALM, "LIMIT-EMPTY-FRAMES")
  end

  # CVE-2019-9518 variant: DATA frame with padding only (0 content bytes).
  def test_padded_empty_data_frames
    peer = started(empty_frame_limit: 5)
    peer.headers(1, POST, end_stream: false)
    padded_empty = "\x04\x00\x00\x00\x00".b
    5.times { peer.frame(Frame::DATA, Frame::FLAG_PADDED, 1, padded_empty) }
    refute peer.connection.closed?
    peer.frame(Frame::DATA, Frame::FLAG_PADDED, 1, padded_empty)

    assert_connection_error(peer, Frame::ENHANCE_YOUR_CALM, "LIMIT-EMPTY-FRAMES")
  end

  # References to one large table entry.
  def test_a_header_block_of_indexed_references_to_a_large_entry
    peer = started(max_header_list_size: 8000)
    peer.headers(1, GET + [["x-big", "v" * 3000]])
    peer.frame(Frame::HEADERS, 5, 3, peer.block(GET) + ("\xbe".b * 4000))

    assert_equal [3, refusal(431, "HPACK-LIST-SIZE")], peer.heads.last
    refute peer.connection.closed?
  end

  # RFC 9113 6.5.3
  def test_settings_acknowledgement_deadline
    peer = Peer.new(settings_timeout: 5.0)
    peer.connection.start(100.0)
    peer.feed(Frame::PREFACE + peer.frame_bytes(Frame::SETTINGS, 0, 0, ""))
    peer.tick(104.9)
    refute peer.connection.closed?
    peer.tick(105.0)

    assert_connection_error(peer, Frame::SETTINGS_TIMEOUT, "TIMEOUT-SETTINGS-ACK")
    assert_equal(-1.0, peer.connection.next_deadline)
  end

  def test_header_completion_deadline
    peer = started(header_timeout: 3.0)
    peer.now = 200.0
    peer.headers(1, GET, end_headers: false)
    assert_equal 203.0, peer.connection.next_deadline
    peer.tick(202.0)
    refute peer.connection.closed?
    peer.tick(203.5)

    assert_connection_error(peer, Frame::ENHANCE_YOUR_CALM, "TIMEOUT-HEADERS")
  end

  def test_closed_streams_are_remembered_up_to_a_bound
    peer = started(reset_limit: 10_000)
    300.times do |i|
      peer.headers((i * 2) + 1, GET, end_stream: false)
      peer.connection.reset((i * 2) + 1, Frame::CANCEL)
    end
    peer.data(599, "in flight")
    refute peer.connection.closed?

    assert_operator peer.connection.instance_variable_get(:@closed_reasons).length, :<=, Connection::CLOSED_MEMORY
    peer.data(1, "old")
    assert_stream_error(peer, 1, Frame::STREAM_CLOSED)
  end

  def test_counts_data_on_server_reset_stream
    peer = started(refusal_limit: 2, initial_window_size: 4)
    peer.headers(1, POST, end_stream: false)
    peer.connection.reset(1, Frame::CANCEL)
    frame = String.new(encoding: Encoding::BINARY)
    Frame.write_data(frame, 1, "abcde", 0, 5, false)
    3.times { peer.feed(frame) }
    assert peer.connection.closed?

    peer2 = started(refusal_limit: 2)
    peer2.headers(1, POST, end_stream: false)
    peer2.connection.reset(1, Frame::CANCEL)
    empty = String.new(encoding: Encoding::BINARY)
    Frame.write_data(empty, 1, "", 0, 0, false)
    3.times { peer2.feed(empty) }
    assert peer2.connection.closed?
  end

  def test_counts_post_goaway_headers
    peer = started(refusal_limit: 2)
    peer.connection.goaway_final
    3.times { |i| peer.headers((i * 2) + 1, GET, end_stream: true) }
    assert peer.connection.closed?
  end

  def test_even_stream_frames_trigger_stream_idle_connection_error
    [:window_update, :rst_stream, :data].each do |kind|
      peer = started
      peer.headers(3, GET, end_stream: true)
      case kind
      when :window_update
        peer.feed(peer.frame_bytes(Frame::WINDOW_UPDATE, 0, 2, [100].pack("N")))
      when :rst_stream
        peer.rst_stream(2, Frame::CANCEL)
      when :data
        buf = String.new(encoding: Encoding::BINARY)
        Frame.write_data(buf, 2, "x", 0, 1, true)
        peer.feed(buf)
      end
      assert peer.connection.closed?, "#{kind} on idle even stream 2 did not close connection with PROTOCOL_ERROR"
      assert_equal "STREAM-IDLE", peer.events.last.last
    end
  end

  def test_limit_concurrent_streams_ignores_in_flight_data_within_window
    peer = started(max_concurrent_streams: 1, refusal_limit: 10)
    peer.headers(1, POST, end_stream: false)
    peer.headers(3, POST, end_stream: false)
    buf = String.new(encoding: Encoding::BINARY)
    15.times { |i| Frame.write_data(buf, 3, "x", 0, 1, i == 14) }
    peer.feed(buf)
    refute peer.connection.closed?, "in-flight DATA on LIMIT-CONCURRENT-STREAMS refused upload killed the connection"
  end

  def test_zero_initial_window_does_not_emit_zero_window_update
    peer = started(initial_window_size: 0)
    peer.headers(1, POST, end_stream: false)
    peer.connection.take_output
    peer.connection.consume(1, 0)
    out = peer.connection.take_output
    assert_equal "", out, "consume(1, 0) with initial_window_size=0 emitted illegal WINDOW_UPDATE(0)"
  end
end
