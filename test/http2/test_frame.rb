require "test_helper"
require "tana/http2/frame"

class TestFrame < Minitest::Test
  include TanaTest

  Frame = Tana::HTTP2::Frame

  def frame(type, flags, stream_id, payload)
    out = binary("")
    Frame.write_header(out, payload.bytesize, type, flags, stream_id)
    out << payload.b
  end

  def check(type, flags, stream_id, payload)
    Frame.check(frame(type, flags, stream_id, payload), 0)
  end

  # RFC 9113 4.1
  def test_write_header
    assert_equal "\x00\x00\x04\x01\x05\x00\x00\x00\x01abcd".b, frame(Frame::HEADERS, 0x5, 1, "abcd")
    assert_equal [0, 0, 4, 3, 0, 0x7f, 0xff, 0xff, 0xff], frame(Frame::RST_STREAM, 0, 0xffffffff, "abcd").bytes.take(9)
    assert_equal [0, 0x40, 0], frame(Frame::DATA, 0, 3, "x" * 16_384).bytes.take(3)
    assert_equal Encoding::BINARY, frame(Frame::DATA, 0, 3, "é").encoding
  end

  def test_read_header_at_a_position
    buffer = binary("junk") + frame(Frame::DATA, Frame::FLAG_END_STREAM, 5, "hello") + frame(Frame::PING, 0, 0, "12345678")

    assert_equal 14, Frame.size(buffer, 4, 16_384)
    assert_equal 5, Frame.length(buffer, 4)
    assert_equal Frame::DATA, Frame.type(buffer, 4)
    assert_equal Frame::FLAG_END_STREAM, Frame.flags(buffer, 4)
    assert_equal 5, Frame.stream_id(buffer, 4)
    assert_equal 17, Frame.size(buffer, 18, 16_384)
    assert_equal Frame::PING, Frame.type(buffer, 18)
  end

  def test_the_reserved_bit_of_the_stream_id_is_ignored
    buffer = hex("000000 00 00 80000003")

    assert_equal 3, Frame.stream_id(buffer, 0)
  end

  def test_size_is_0_until_the_frame_is_whole
    wire = frame(Frame::DATA, 0, 1, "hello")

    (0...wire.bytesize).each { |n| assert_equal 0, Frame.size(wire.byteslice(0, n), 0, 16_384) }
    assert_equal 14, Frame.size(wire, 0, 16_384)
    assert_equal 0, Frame.size(wire, 14, 16_384)
  end

  # RFC 9113 4.2
  def test_size_above_the_limit
    wire = frame(Frame::DATA, 0, 1, "x" * 16_385)

    assert_rule("FRAME-SIZE-LIMIT") { Frame.size(wire.byteslice(0, 9), 0, 16_384) }
    assert_equal 16_394, Frame.size(wire, 0, 16_385)
  end

  def test_content_of_data
    buffer = frame(Frame::DATA, 0, 1, "hello")
    assert_equal [9, 5], [Frame.content_offset(buffer, 0), Frame.content_length(buffer, 0)]

    buffer = frame(Frame::DATA, Frame::FLAG_PADDED, 1, "\x03hello\0\0\0")
    assert_equal [10, 5], [Frame.content_offset(buffer, 0), Frame.content_length(buffer, 0)]

    buffer = frame(Frame::DATA, Frame::FLAG_PADDED, 1, "\x00")
    assert_equal [10, 0], [Frame.content_offset(buffer, 0), Frame.content_length(buffer, 0)]
  end

  def test_content_of_headers
    buffer = frame(Frame::HEADERS, Frame::FLAG_END_HEADERS, 1, "\x82\x84")
    assert_equal [9, 2], [Frame.content_offset(buffer, 0), Frame.content_length(buffer, 0)]
    assert_equal 0, Frame.dependency(buffer, 0)

    buffer = frame(Frame::HEADERS, Frame::FLAG_PRIORITY, 1, "\x80\x00\x00\x07\x10\x82\x84")
    assert_equal [14, 2], [Frame.content_offset(buffer, 0), Frame.content_length(buffer, 0)]
    assert_equal 7, Frame.dependency(buffer, 0)

    buffer = frame(Frame::HEADERS, Frame::FLAG_PRIORITY | Frame::FLAG_PADDED, 1, "\x02\x00\x00\x00\x09\x10\x82\x84\0\0")
    assert_equal [15, 2], [Frame.content_offset(buffer, 0), Frame.content_length(buffer, 0)]
    assert_equal 9, Frame.dependency(buffer, 0)

    buffer = frame(Frame::PRIORITY, 0, 3, "\x00\x00\x00\x03\x10")
    assert_equal 3, Frame.dependency(buffer, 0)
  end

  def test_content_of_push_promise
    buffer = frame(Frame::PUSH_PROMISE, Frame::FLAG_PADDED, 1, "\x01\x00\x00\x00\x02\x82\0")

    assert_equal [14, 1], [Frame.content_offset(buffer, 0), Frame.content_length(buffer, 0)]
  end

  def test_settings
    out = binary("")
    Frame.write_settings(out, 2)
    Frame.write_setting(out, Frame::SETTINGS_MAX_CONCURRENT_STREAMS, 100)
    Frame.write_setting(out, Frame::SETTINGS_INITIAL_WINDOW_SIZE, 0x7fffffff)

    assert_equal "00000c040000000000" "000300000064" "00047fffffff", unhex(out)
    Frame.check(out, 0)
    assert_equal 2, Frame.setting_count(out, 0)
    assert_equal [3, 100], [Frame.setting_id(out, 0, 0), Frame.setting_value(out, 0, 0)]
    assert_equal [4, 0x7fffffff], [Frame.setting_id(out, 0, 1), Frame.setting_value(out, 0, 1)]

    out = binary("")
    Frame.write_settings_ack(out)
    assert_equal "000000040100000000", unhex(out)
  end

  # RFC 9113 6.5.2
  def test_setting_values
    Frame.check_setting(Frame::SETTINGS_ENABLE_PUSH, 1)
    Frame.check_setting(Frame::SETTINGS_INITIAL_WINDOW_SIZE, 0x7fffffff)
    Frame.check_setting(Frame::SETTINGS_MAX_FRAME_SIZE, 16_384)
    Frame.check_setting(Frame::SETTINGS_MAX_FRAME_SIZE, 0xffffff)
    Frame.check_setting(Frame::SETTINGS_HEADER_TABLE_SIZE, 0xffffffff)
    Frame.check_setting(0x4a4a, 0xffffffff)

    Frame.check_setting(Frame::SETTINGS_NO_RFC7540_PRIORITIES, 1)
    Frame.check_setting(Frame::SETTINGS_ENABLE_CONNECT_PROTOCOL, 2)
    assert_rule("SETTINGS-NO-RFC7540-PRIORITIES") { Frame.check_setting(Frame::SETTINGS_NO_RFC7540_PRIORITIES, 2) }
    assert_rule("SETTINGS-ENABLE-PUSH") { Frame.check_setting(Frame::SETTINGS_ENABLE_PUSH, 2) }
    assert_rule("SETTINGS-INITIAL-WINDOW-SIZE") { Frame.check_setting(Frame::SETTINGS_INITIAL_WINDOW_SIZE, 0x80000000) }
    assert_rule("SETTINGS-MAX-FRAME-SIZE") { Frame.check_setting(Frame::SETTINGS_MAX_FRAME_SIZE, 16_383) }
    assert_rule("SETTINGS-MAX-FRAME-SIZE") { Frame.check_setting(Frame::SETTINGS_MAX_FRAME_SIZE, 0x1000000) }
  end

  def test_write_data
    out = binary("")
    Frame.write_data(out, 1, "hello world", 6, 5, true)
    Frame.write_data(out, 3, "héllo", 0, 6, false)

    assert_equal "000005000100000001" + unhex("world") + "000006000000000003" + unhex("héllo".b), unhex(out)
    assert_equal Encoding::BINARY, out.encoding
  end

  def test_write_headers
    out = binary("")
    Frame.write_headers(out, 1, "\x82\x84".b, true, 16_384)
    assert_equal "000002010500000001" "8284", unhex(out)

    out = binary("")
    Frame.write_headers(out, 3, "abcdefgh".b, false, 3)
    assert_equal(
      "000003010000000003" + unhex("abc") + "000003090000000003" + unhex("def") + "000002090400000003" + unhex("gh"),
      unhex(out),
    )

    out = binary("")
    Frame.write_headers(out, 3, "abcdef".b, false, 3)
    assert_equal "000003010000000003" + unhex("abc") + "000003090400000003" + unhex("def"), unhex(out)
  end

  def test_write_control_frames
    out = binary("")
    Frame.write_rst_stream(out, 5, Frame::CANCEL)
    assert_equal "000004030000000005" "00000008", unhex(out)

    out = binary("")
    Frame.write_ping(out, true, "..12345678", 2)
    assert_equal "000008060100000000" + unhex("12345678"), unhex(out)

    out = binary("")
    Frame.write_goaway(out, 7, Frame::PROTOCOL_ERROR, "bad")
    assert_equal "00000b070000000000" "00000007" "00000001" + unhex("bad"), unhex(out)

    out = binary("")
    Frame.write_window_update(out, 0, 0x7fff0000)
    assert_equal "000004080000000000" "7fff0000", unhex(out)
  end

  def test_written_frames_pass_check
    out = binary("")
    Frame.write_data(out, 1, "x", 0, 1, true)
    Frame.write_headers(out, 1, "\x82".b, true, 16_384)
    Frame.write_rst_stream(out, 1, 0)
    Frame.write_settings_ack(out)
    Frame.write_ping(out, false, "12345678", 0)
    Frame.write_goaway(out, 1, 0, "")
    Frame.write_window_update(out, 1, 1)
    position = 0
    count = 0
    while (size = Frame.size(out, position, 16_384)) > 0
      Frame.check(out, position)
      position += size
      count += 1
    end

    assert_equal 7, count
    assert_equal out.bytesize, position
  end

  # RFC 9113 section 6
  def test_stream_id_rules
    [Frame::DATA, Frame::HEADERS, Frame::PRIORITY, Frame::RST_STREAM, Frame::PUSH_PROMISE, Frame::CONTINUATION].each do |type|
      assert_rule("FRAME-STREAM-ZERO") { check(type, 0, 0, "\0\0\0\0\0") }
    end
    assert_rule("FRAME-STREAM-NONZERO") { check(Frame::SETTINGS, 0, 1, "") }
    assert_rule("FRAME-STREAM-NONZERO") { check(Frame::PING, 0, 1, "12345678") }
    assert_rule("FRAME-STREAM-NONZERO") { check(Frame::GOAWAY, 0, 1, "\0" * 8) }
    check(Frame::WINDOW_UPDATE, 0, 0, "\0\0\0\1")
    check(Frame::WINDOW_UPDATE, 0, 1, "\0\0\0\1")
  end

  def test_length_rules
    assert_rule("FRAME-PRIORITY-SIZE") { check(Frame::PRIORITY, 0, 1, "\0\0\0\0") }
    assert_rule("FRAME-PRIORITY-SIZE") { check(Frame::PRIORITY, 0, 1, "\0\0\0\0\0\0") }
    assert_rule("FRAME-RST-STREAM-SIZE") { check(Frame::RST_STREAM, 0, 1, "\0\0\0") }
    assert_rule("FRAME-SETTINGS-SIZE") { check(Frame::SETTINGS, 0, 0, "\0\0\0\0\0") }
    assert_rule("FRAME-SETTINGS-ACK-SIZE") { check(Frame::SETTINGS, Frame::FLAG_ACK, 0, "\0\0\0\0\0\0") }
    assert_rule("FRAME-PING-SIZE") { check(Frame::PING, 0, 0, "1234567") }
    assert_rule("FRAME-PING-SIZE") { check(Frame::PING, 0, 0, "123456789") }
    assert_rule("FRAME-GOAWAY-SIZE") { check(Frame::GOAWAY, 0, 0, "\0" * 7) }
    assert_rule("FRAME-WINDOW-UPDATE-SIZE") { check(Frame::WINDOW_UPDATE, 0, 0, "\0\0\0") }
    check(Frame::SETTINGS, 0, 0, "")
    check(Frame::GOAWAY, 0, 0, ("\0" * 8) + "debug")
    check(Frame::DATA, 0, 1, "")
    check(Frame::CONTINUATION, 0, 1, "")
  end

  # RFC 9113 6.9
  def test_window_update_of_0
    assert_rule("FRAME-WINDOW-UPDATE-ZERO") { check(Frame::WINDOW_UPDATE, 0, 0, "\0\0\0\0") }
    assert_rule("FRAME-WINDOW-UPDATE-ZERO") { check(Frame::WINDOW_UPDATE, 0, 1, "\x80\0\0\0") }
  end

  # RFC 9113 6.1 and 6.2
  def test_padding_rules
    check(Frame::DATA, Frame::FLAG_PADDED, 1, "\x00")
    check(Frame::DATA, Frame::FLAG_PADDED, 1, "\x02a\0\0")
    assert_rule("FRAME-SHORT") { check(Frame::DATA, Frame::FLAG_PADDED, 1, "") }
    assert_rule("FRAME-PADDING") { check(Frame::DATA, Frame::FLAG_PADDED, 1, "\x01") }
    assert_rule("FRAME-PADDING") { check(Frame::DATA, Frame::FLAG_PADDED, 1, "\x04a\0\0") }

    check(Frame::HEADERS, Frame::FLAG_PRIORITY, 1, "\0\0\0\0\0")
    check(Frame::HEADERS, Frame::FLAG_PRIORITY | Frame::FLAG_PADDED, 1, "\x01\0\0\0\0\0\0")
    assert_rule("FRAME-SHORT") { check(Frame::HEADERS, Frame::FLAG_PRIORITY, 1, "\0\0\0\0") }
    assert_rule("FRAME-SHORT") { check(Frame::HEADERS, Frame::FLAG_PRIORITY | Frame::FLAG_PADDED, 1, "\0\0\0\0\0") }
    assert_rule("FRAME-SHORT") { check(Frame::HEADERS, Frame::FLAG_PRIORITY | Frame::FLAG_PADDED, 1, "\x02\0\0\0\0\0\0") }
    assert_rule("FRAME-PADDING") { check(Frame::HEADERS, Frame::FLAG_PRIORITY | Frame::FLAG_PADDED, 1, "\x07\0\0\0\0\0\0") }
    check(Frame::PUSH_PROMISE, Frame::FLAG_PADDED, 1, "\x01\0\0\0\2\0")
    assert_rule("FRAME-SHORT") { check(Frame::PUSH_PROMISE, Frame::FLAG_PADDED, 1, "\x02\0\0\0\2\0") }
    assert_rule("FRAME-PADDING") { check(Frame::PUSH_PROMISE, Frame::FLAG_PADDED, 1, "\x06\0\0\0\2\0") }
    assert_rule("FRAME-SHORT") { check(Frame::PUSH_PROMISE, 0, 1, "\0\0\0") }
  end

  def test_a_frame_of_another_type_passes
    check(0x0a, 0xff, 0, "anything")
    check(0xff, 0xff, 9, "")
  end

  def test_preface
    assert_equal 24, Frame::PREFACE.bytesize
    assert_equal Encoding::BINARY, Frame::PREFACE.encoding
    assert Frame::PREFACE.frozen?
  end

  def test_write_data_slices_non_ascii_utf8_across_frames
    utf8 = ("© 棚 — " * 3000).encode(Encoding::UTF_8)
    assert_operator utf8.bytesize, :>, 16_384

    out = binary("")
    Frame.write_data(out, 1, utf8, 0, 16_384, false)
    Frame.write_data(out, 1, utf8, 16_384, utf8.bytesize - 16_384, true)

    pos = 0
    reassembled = binary("")
    while (size = Frame.size(out, pos, 32_768)) > 0
      Frame.check(out, pos)
      reassembled << out.byteslice(Frame.content_offset(out, pos), Frame.content_length(out, pos))
      pos += size
    end
    assert_equal utf8.b, reassembled
  end
end
