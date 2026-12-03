require "support/connection_helper"

class TestConnection < Minitest::Test
  include ConnectionTest

  def test_start_writes_settings_and_the_connection_window
    peer = Peer.new
    peer.connection.start(peer.now)
    peer.drain
    settings = peer.sent(Frame::SETTINGS)[0][2].unpack("nN" * 6).each_slice(2).to_h

    assert_equal({ 3 => 100, 4 => 262_144, 5 => 16_384, 6 => 65_536, 8 => 1, 9 => 1 }, settings)
    assert_equal [[0, 0, [1_048_576 - 65_535].pack("N")]], peer.sent(Frame::WINDOW_UPDATE)
    assert_equal 110.0, peer.connection.next_deadline
  end

  def test_settings_are_acknowledged
    peer = Peer.new
    peer.connection.start(peer.now)
    peer.feed(Frame::PREFACE + peer.frame_bytes(Frame::SETTINGS, 0, 0, ""))

    assert_equal [Frame::FLAG_ACK, 0, ""], peer.sent(Frame::SETTINGS)[1]
    assert_equal 110.0, peer.connection.next_deadline
    peer.frame(Frame::SETTINGS, Frame::FLAG_ACK, 0, "")
    assert_equal(-1.0, peer.connection.next_deadline)
    assert_empty peer.events
  end

  def test_input_in_single_bytes
    peer = Peer.new
    peer.connection.start(peer.now)
    wire = Frame::PREFACE + peer.frame_bytes(Frame::SETTINGS, 0, 0, "") +
      peer.frame_bytes(Frame::HEADERS, 5, 1, peer.block(GET))
    wire.each_char { |byte| peer.feed(byte) }

    assert_equal [[:headers, 1], [:end_stream, 1]], peer.event_names
  end

  def test_utf8_body_spans_data_frames_from_a_nonzero_offset
    peer = started
    peer.headers(1, GET)
    body = ("prefix" + "€" * 12_000 + "tail").freeze
    connection = peer.connection
    assert connection.send_head(1, 200, fields([]), false)
    assert_equal 36_000, connection.send_data(1, body, 6, 36_000, true)
    peer.drain

    frames = peer.sent(Frame::DATA)
    assert_equal [0, 0, Frame::FLAG_END_STREAM], frames.map(&:first)
    assert_equal body.byteslice(6, 36_000).b, frames.map(&:last).join
    assert_equal Encoding::UTF_8, body.encoding
  end

  def test_get_and_response
    peer = started
    peer.headers(1, GET + [["accept", "*/*"]])
    connection = peer.connection
    stream = connection.stream(1)

    assert_equal [[:headers, 1], [:end_stream, 1]], peer.event_names
    assert_equal "/", stream.fields[":path"]
    assert_equal "*/*", stream.fields["accept"]
    assert_equal(-1, stream.content_length)
    assert stream.remote_closed
    refute stream.tunnel
    assert_equal 1, connection.last_stream_id

    assert connection.send_head(1, 200, fields([["content-type", "text/plain"]]), false)
    assert_equal 5, connection.send_data(1, "hello", 0, 5, true)
    peer.drain

    assert_equal [[1, [[":status", "200"], ["content-type", "text/plain"]]]], peer.heads
    assert_equal [[Frame::FLAG_END_STREAM, 1, "hello"]], peer.sent(Frame::DATA)
    assert_nil connection.stream(1)
    assert_equal 0, connection.stream_count
    refute connection.send_head(1, 200, fields([]), true)
    assert_equal(-1, connection.send_data(1, "x", 0, 1, true))
  end

  def test_response_without_a_body_informational_head_and_trailers
    peer = started
    peer.headers(1, GET)
    peer.headers(3, GET)
    connection = peer.connection

    assert connection.send_head(1, 204, fields([]), true)
    assert connection.send_head(3, 103, fields([["link", "</a.css>; rel=preload"]]), false)
    refute connection.stream(3).head_sent
    assert connection.send_head(3, 200, fields([]), false)
    assert connection.stream(3).head_sent
    assert_equal 0, connection.send_data(3, "", 0, 0, false)
    assert connection.send_trailers(3, fields([["x-checksum", "abc"]]))
    peer.drain

    assert_equal(
      [[1, [[":status", "204"]]], [3, [[":status", "103"], ["link", "</a.css>; rel=preload"]]], [3, [[":status", "200"]]], [3, [["x-checksum", "abc"]]]],
      peer.heads,
    )
    assert_equal [5, 4, 4, 5], peer.sent(Frame::HEADERS).map(&:first)
    assert_equal 0, connection.stream_count
  end

  def test_an_empty_body_ends_with_an_empty_data_frame
    peer = started
    peer.headers(1, GET)
    peer.connection.send_head(1, 200, fields([]), false)

    assert_equal 0, peer.connection.send_data(1, "", 0, 0, true)
    assert_equal [[Frame::FLAG_END_STREAM, 1, ""]], peer.drain.sent(Frame::DATA)
    assert_equal 0, peer.connection.stream_count
  end

  def test_a_long_response_head_uses_continuation_frames
    peer = started
    peer.headers(1, GET)
    value = "v" * 40_000
    peer.connection.send_head(1, 200, fields([["x-long", value]]), true)
    peer.drain

    assert_equal [[1, [[":status", "200"], ["x-long", value]]]], peer.heads
    assert_equal 2, peer.sent(Frame::CONTINUATION).length
    assert_equal [16_384, 16_384], [peer.sent(Frame::HEADERS)[0][2].bytesize, peer.sent(Frame::CONTINUATION)[0][2].bytesize]
  end

  def test_request_body_and_window_updates
    peer = started(initial_window_size: 1000, connection_window_size: 65_535)
    peer.headers(1, POST + [["content-length", "900"]], end_stream: false)
    peer.data(1, "a" * 400)
    peer.data(1, "b" * 300)
    connection = peer.connection
    stream = connection.stream(1)

    assert_equal [[:headers, 1], [:data, 1]], peer.event_names
    assert_equal 900, stream.content_length
    assert_equal ("a" * 400) + ("b" * 300), connection.take_body(stream)
    assert_equal "", stream.body
    assert_empty peer.sent(Frame::WINDOW_UPDATE)

    connection.consume(1, 400)
    assert_empty peer.drain.sent(Frame::WINDOW_UPDATE)
    connection.consume(1, 300)
    assert_equal [[0, 1, [700].pack("N")]], peer.drain.sent(Frame::WINDOW_UPDATE)

    peer.data(1, "c" * 200, end_stream: true)
    assert_equal [[:headers, 1], [:data, 1], [:data, 1], [:end_stream, 1]], peer.event_names
    assert_equal "c" * 200, connection.take_body(stream)
    connection.consume(1, 200)
    assert_equal 1, peer.drain.sent(Frame::WINDOW_UPDATE).length
  end

  def test_the_connection_window_is_returned_in_batches
    peer = started(initial_window_size: 65_535, connection_window_size: 65_535)
    peer.headers(1, POST, end_stream: false)
    3.times { peer.data(1, "x" * 16_000) }
    stream = peer.connection.stream(1)
    peer.connection.take_body(stream)
    peer.connection.consume(1, 48_000)

    assert_equal [[0, 1, [48_000].pack("N")], [0, 0, [48_000].pack("N")]], peer.drain.sent(Frame::WINDOW_UPDATE)
  end

  def test_padding_is_returned_to_the_windows_on_arrival
    peer = started(initial_window_size: 100, connection_window_size: 65_535)
    peer.headers(1, POST, end_stream: false)
    peer.frame(Frame::DATA, Frame::FLAG_PADDED, 1, "\x3cab" + ("\0" * 60))

    assert_equal "ab", peer.connection.stream(1).body
    assert_equal [[0, 1, [61].pack("N")]], peer.sent(Frame::WINDOW_UPDATE)
    assert_equal 2, peer.connection.stream(1).unconsumed
  end

  def test_trailers
    peer = started
    peer.headers(1, POST, end_stream: false)
    peer.data(1, "body")
    peer.headers(1, [["x-checksum", "abc"]])
    stream = peer.connection.stream(1)

    assert_equal [[:headers, 1], [:data, 1], [:end_stream, 1]], peer.event_names
    assert_equal "abc", stream.trailers["x-checksum"]
    assert stream.remote_closed
  end

  def test_send_data_within_the_stream_window
    peer = started({ Frame::SETTINGS_INITIAL_WINDOW_SIZE => 10 })
    peer.headers(1, GET)
    connection = peer.connection
    connection.send_head(1, 200, fields([]), false)

    assert_equal 10, connection.send_capacity(1)
    assert_equal 10, connection.send_data(1, "0123456789abcdef", 0, 16, true)
    assert_equal 0, connection.send_data(1, "0123456789abcdef", 10, 6, true)
    assert_equal 0, connection.send_capacity(1)
    assert_equal [[0, 1, "0123456789"]], peer.drain.sent(Frame::DATA)

    peer.window_update(1, 4)
    assert_equal [:window, 1], peer.event_names.last
    assert_equal 4, connection.send_data(1, "0123456789abcdef", 10, 6, true)
    peer.window_update(1, 100)
    assert_equal 2, connection.send_data(1, "0123456789abcdef", 14, 2, true)
    assert_equal [[0, 1, "0123456789"], [0, 1, "abcd"], [1, 1, "ef"]], peer.drain.sent(Frame::DATA)
    assert_equal 0, connection.stream_count
  end

  def test_send_data_within_the_connection_window_and_the_frame_size
    peer = started({ Frame::SETTINGS_INITIAL_WINDOW_SIZE => 1_000_000 })
    peer.headers(1, GET)
    peer.headers(3, GET)
    connection = peer.connection
    body = "x" * 70_000

    assert_equal 65_535, connection.send_data(1, body, 0, 70_000, false)
    assert_equal 0, connection.send_data(3, body, 0, 70_000, false)
    assert_equal [16_384, 16_384, 16_384, 16_383], peer.drain.sent(Frame::DATA).map { |frame| frame[2].bytesize }

    peer.window_update(0, 10)
    assert_equal [:window, 0], peer.event_names.last
    assert_equal 10, connection.send_data(3, body, 0, 70_000, false)
  end

  def test_a_larger_frame_size_and_a_window_change_from_settings
    peer = started({ Frame::SETTINGS_MAX_FRAME_SIZE => 32_768, Frame::SETTINGS_INITIAL_WINDOW_SIZE => 10 })
    peer.headers(1, GET)
    connection = peer.connection

    assert_equal 10, connection.send_data(1, "x" * 40_000, 0, 40_000, false)
    peer.frame(Frame::SETTINGS, 0, 0, [Frame::SETTINGS_INITIAL_WINDOW_SIZE, 50_000].pack("nN"))
    assert_equal [:window, 0], peer.event_names.last
    assert_equal 39_990, connection.send_data(1, "x" * 40_000, 10, 39_990, false)
    assert_equal [10, 32_768, 7222], peer.drain.sent(Frame::DATA).map { |frame| frame[2].bytesize }

    peer.frame(Frame::SETTINGS, 0, 0, [Frame::SETTINGS_INITIAL_WINDOW_SIZE, 0].pack("nN"))
    assert_equal 0, connection.send_capacity(1)
    assert_equal(-40_000, connection.stream(1).send_window)
  end

  def test_reset_by_the_peer
    peer = started
    peer.headers(1, POST, end_stream: false)
    peer.data(1, "abc")
    peer.rst_stream(1, Frame::CANCEL)

    assert_equal [:reset, 1, Frame::CANCEL, ""], peer.events.last
    assert_nil peer.connection.stream(1)
    assert_equal(-1, peer.connection.send_data(1, "x", 0, 1, true))
    peer.data(1, "late")
    assert_equal [[1, Frame::STREAM_CLOSED]], peer.resets
    refute peer.connection.closed?
  end

  def test_reset_by_the_app
    peer = started
    peer.headers(1, POST, end_stream: false)

    assert peer.connection.reset(1, Frame::INTERNAL_ERROR)
    refute peer.connection.reset(1, Frame::INTERNAL_ERROR)
    assert_equal [[1, Frame::INTERNAL_ERROR]], peer.drain.resets

    peer.data(1, "in flight")
    peer.headers(1, [["x-trailer", "1"]])
    peer.window_update(1, 10)
    assert_equal [[1, Frame::INTERNAL_ERROR]], peer.resets
    assert_equal [[:headers, 1]], peer.event_names
    refute peer.connection.closed?
  end

  def test_ping_is_acknowledged
    peer = started
    peer.frame(Frame::PING, 0, 0, "12345678")
    peer.frame(Frame::PING, Frame::FLAG_ACK, 0, "abcdefgh")

    assert_equal [[Frame::FLAG_ACK, 0, "12345678"]], peer.sent(Frame::PING)
  end

  def test_ping_from_the_server_and_ready
    peer = Peer.new
    peer.connection.start(peer.now)
    refute peer.connection.ready?
    peer.feed(Frame::PREFACE)
    refute peer.connection.ready?
    peer.feed(peer.frame_bytes(Frame::SETTINGS, 0, 0, ""))
    assert peer.connection.ready?

    peer.connection.send_ping("tanaping")
    assert_equal [[0, 0, "tanaping"]], peer.drain.sent(Frame::PING)
  end

  def test_priority_and_unknown_frames_are_ignored
    peer = started
    peer.frame(Frame::PRIORITY, 0, 1, "\x00\x00\x00\x01\x10")
    peer.frame(Frame::PRIORITY, 0, 9, "\x00\x00\x00\x03\x10")
    peer.frame(0x4a, 0xff, 3, "anything")
    peer.frame(Frame::HEADERS, 0x25, 1, "\x00\x00\x00\x01\x10" + peer.block(GET))

    assert_equal [[:headers, 1], [:end_stream, 1]], peer.event_names
    assert_empty peer.frames
  end

  def test_goaway_from_the_peer
    peer = started
    peer.frame(Frame::GOAWAY, 0, 0, [0, Frame::NO_ERROR].pack("NN"))

    assert_equal [[:goaway, 0, Frame::NO_ERROR, ""]], peer.events
    refute peer.connection.closed?
  end

  # RFC 9113 6.8
  def test_graceful_shutdown_in_two_steps
    peer = started
    peer.headers(1, GET)
    connection = peer.connection
    connection.goaway
    connection.goaway
    peer.headers(3, GET)

    assert_equal [[0x7fffffff, Frame::NO_ERROR].pack("NN")], peer.drain.sent(Frame::GOAWAY).map(&:last)
    assert_equal 2, connection.stream_count

    connection.goaway_final
    peer.headers(5, GET + [["x-new", "1"]])
    peer.data(5, "ignored")
    assert_equal [0x7fffffff, 3], peer.drain.sent(Frame::GOAWAY).map { |frame| frame[2].unpack1("N") }
    assert_equal 2, connection.stream_count
    assert_empty peer.resets

    connection.send_head(1, 200, fields([]), true)
    connection.send_head(3, 200, fields([]), true)
    assert_equal 0, connection.stream_count
    refute connection.closed?

    peer.headers(7, GET + [["x-new", "1"]])
    connection.close(Frame::NO_ERROR, "done")
    assert_equal [3, Frame::NO_ERROR], peer.drain.goaway
    assert_equal 0, connection.stream_count
  end

  def test_close_by_the_server
    peer = started
    peer.headers(1, GET)
    peer.connection.close(Frame::NO_ERROR, "bye")
    peer.headers(3, GET)

    assert peer.connection.closed?
    assert_equal [1, Frame::NO_ERROR], peer.drain.goaway
    assert_equal [[:headers, 1], [:end_stream, 1]], peer.event_names
    assert_equal(-1.0, peer.connection.next_deadline)
  end

  # RFC 8441
  def test_extended_connect_is_a_tunnel
    peer = started
    connect = [
      [":method", "CONNECT"], [":scheme", "https"], [":authority", "example.com"], [":path", "/cable"],
      [":protocol", "websocket"], ["sec-websocket-version", "13"],
    ]
    peer.headers(1, connect, end_stream: false)
    connection = peer.connection
    stream = connection.stream(1)

    assert stream.tunnel
    assert_equal "websocket", stream.fields[":protocol"]
    assert connection.send_head(1, 200, fields([]), false)
    peer.data(1, "client frame")
    assert_equal "client frame", connection.take_body(stream)
    assert_equal 12, connection.send_data(1, "server frame", 0, 12, false)
    peer.data(1, "", end_stream: true)
    assert_equal [[:headers, 1], [:data, 1], [:end_stream, 1]], peer.event_names
    assert_equal 0, connection.send_data(1, "", 0, 0, true)
    assert_equal [[0, 1, "server frame"], [1, 1, ""]], peer.drain.sent(Frame::DATA)
    assert_equal 0, connection.stream_count
  end

  def test_headers_on_a_tunnel_are_a_stream_error
    peer = started
    connect = [[":method", "CONNECT"], [":scheme", "https"], [":authority", "example.com"], [":path", "/cable"], [":protocol", "websocket"]]
    peer.headers(1, connect, end_stream: false)
    peer.headers(1, [["x-trailer", "1"]])

    assert_equal [[1, Frame::PROTOCOL_ERROR]], peer.resets
    assert_equal [:reset, 1, Frame::PROTOCOL_ERROR, "REQUEST-TRAILERS-TUNNEL"], peer.events.last
  end

  def test_the_hpack_table_is_shared_by_the_streams_of_a_connection
    peer = started
    peer.headers(1, GET + [["x-token", "abc"]])
    peer.headers(3, GET + [["x-token", "abc"]])

    assert_equal "abc", peer.connection.stream(3).fields["x-token"]
    peer.connection.send_head(1, 200, fields([["x-reply", "one"]]), true)
    peer.connection.send_head(3, 200, fields([["x-reply", "one"]]), true)
    peer.drain
    assert_equal peer.heads[0][1], peer.heads[1][1]
    assert_operator peer.sent(Frame::HEADERS)[1][2].bytesize, :<, peer.sent(Frame::HEADERS)[0][2].bytesize
  end
end
