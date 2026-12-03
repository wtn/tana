require "test_helper"
require "tana/websocket"
require "tana/websocket/decoder"

class TestWebSocket < Minitest::Test
  include TanaTest

  WS = Tana::WebSocket
  Decoder = Tana::WebSocket::Decoder
  KEY = "\x37\xfa\x21\x3d".b.freeze

  def frame(opcode, payload, fin: true)
    WS.append_masked(binary(""), opcode, payload, fin, KEY)
  end

  # [event, payload] of each event in the bytes, fed in chunks.
  def events(bytes, chunk: bytes.bytesize, decoder: Decoder.new)
    out = []
    position = 0
    while position < bytes.bytesize
      decoder.feed(bytes.byteslice(position, [chunk, 1].max))
      position += [chunk, 1].max
      while (event = decoder.next_event) != Decoder::NONE
        out << [event, decoder.payload]
      end
    end
    out
  end

  # RFC 6455 5.7: the examples.
  def test_rfc_examples
    assert_equal hex("81 05 48 65 6c 6c 6f"), WS.append(binary(""), WS::TEXT, "Hello", true)
    assert_equal hex("81 85 37 fa 21 3d 7f 9f 4d 51 58"), frame(WS::TEXT, "Hello")
    assert_equal hex("01 03 48 65 6c") + hex("80 02 6c 6f"),
      WS.append(WS.append(binary(""), WS::TEXT, "Hel", false), WS::CONTINUATION, "lo", true)
    assert_equal hex("89 05 48 65 6c 6c 6f"), WS.append(binary(""), WS::PING, "Hello", true)
    assert_equal hex("8a 85 37 fa 21 3d 7f 9f 4d 51 58"), frame(WS::PONG, "Hello")
    assert_equal hex("82 7e 01 00"), WS.append(binary(""), WS::BINARY, "x" * 256, true).byteslice(0, 4)
    assert_equal hex("82 7f 00 00 00 00 00 01 00 00"), WS.append(binary(""), WS::BINARY, "x" * 65_536, true).byteslice(0, 10)
  end

  def test_decodes_the_rfc_examples
    assert_equal [[Decoder::TEXT_MESSAGE, "Hello"]], events(hex("81 85 37 fa 21 3d 7f 9f 4d 51 58"))
    assert_equal [[Decoder::TEXT_MESSAGE, "Hello"]], events(hex("81 05 48 65 6c 6c 6f"), decoder: Decoder.new(1000, false))
    assert_equal [[Decoder::PONG_FRAME, "Hello"]], events(hex("8a 85 37 fa 21 3d 7f 9f 4d 51 58"))
  end

  def test_text_and_binary_messages
    bytes = frame(WS::TEXT, "café") + frame(WS::BINARY, "\x00\xff\xfe".b) + frame(WS::TEXT, "")
    [bytes.bytesize, 1, 3, 7].each do |chunk|
      result = events(bytes, chunk: chunk)

      assert_equal [[Decoder::TEXT_MESSAGE, "café"], [Decoder::BINARY_MESSAGE, "\x00\xff\xfe".b], [Decoder::TEXT_MESSAGE, ""]], result
      assert_equal [Encoding::UTF_8, Encoding::BINARY, Encoding::UTF_8], result.map { |_, payload| payload.encoding }
    end
  end

  def test_payload_lengths
    [0, 1, 125, 126, 127, 65_535, 65_536, 70_000].each do |length|
      payload = Random.new(length).bytes(length)
      bytes = frame(WS::BINARY, payload)
      [bytes.bytesize, 4099].each do |chunk|
        assert_equal [[Decoder::BINARY_MESSAGE, payload]], events(bytes, chunk: chunk), "length #{length}"
      end
    end
  end

  def test_fragmented_message_with_a_ping_inside
    bytes = frame(WS::TEXT, "Hel", fin: false) + frame(WS::PING, "p") + frame(WS::CONTINUATION, "", fin: false) +
      frame(WS::CONTINUATION, "lo", fin: true) + frame(WS::BINARY, "b")
    [bytes.bytesize, 1, 5].each do |chunk|
      assert_equal [[Decoder::PING_FRAME, "p"], [Decoder::TEXT_MESSAGE, "Hello"], [Decoder::BINARY_MESSAGE, "b"]], events(bytes, chunk: chunk)
    end
  end

  # A character split between two fragments is one character of the
  # message.
  def test_utf8_across_fragments
    bytes = frame(WS::TEXT, "caf\xC3".b, fin: false) + frame(WS::CONTINUATION, "\xA9".b)

    assert_equal [[Decoder::TEXT_MESSAGE, "café"]], events(bytes)
  end

  def test_close_frames
    decoder = Decoder.new
    decoder.feed(frame(WS::CLOSE, ""))

    assert_equal Decoder::CLOSE_FRAME, decoder.next_event
    assert_equal WS::NO_STATUS, decoder.close_code
    assert_equal "", decoder.payload
    decoder.feed(frame(WS::CLOSE, "\x03\xe8bye caf\xC3\xA9".b))

    assert_equal Decoder::CLOSE_FRAME, decoder.next_event
    assert_equal 1000, decoder.close_code
    assert_equal "bye café", decoder.payload
    assert_equal Encoding::UTF_8, decoder.payload.encoding
  end

  def test_close_codes
    [1000, 1001, 1002, 1003, 1007, 1008, 1009, 1010, 1011, 1012, 1013, 1014, 3000, 4999].each do |code|
      assert WS.close_code?(code), code.to_s
      assert_equal [[Decoder::CLOSE_FRAME, ""]], events(frame(WS::CLOSE, [code].pack("n")))
    end
    [0, 999, 1004, 1005, 1006, 1015, 1016, 2999, 5000, 65_535].each do |code|
      refute WS.close_code?(code), code.to_s
      assert_rule("WEBSOCKET-CLOSE") { events(frame(WS::CLOSE, [code].pack("n"))) }
    end
    assert_rule("WEBSOCKET-CLOSE") { events(frame(WS::CLOSE, "\x03".b)) }
    assert_rule("WEBSOCKET-UTF8") { events(frame(WS::CLOSE, "\x03\xe8\xff".b)) }
  end

  def test_append_close
    assert_equal hex("88 00"), WS.append_close(binary(""), WS::NO_STATUS, "ignored")
    assert_equal hex("88 02 03 e8"), WS.append_close(binary(""), 1000, "")
    assert_equal hex("88 05 03 ea") + "bad", WS.append_close(binary(""), 1002, "bad")
    long = WS.append_close(binary(""), 1000, "r" * 200)

    assert_equal 127, long.bytesize
    assert_equal 125, long.getbyte(1)
    assert_equal [[Decoder::CLOSE_FRAME, "r" * 123]], events(long, decoder: Decoder.new(1000, false))
  end

  def test_reserved_bits_and_opcodes
    [0x40, 0x20, 0x10].each do |bit|
      bytes = frame(WS::TEXT, "x")
      bytes.setbyte(0, bytes.getbyte(0) | bit)

      assert_rule("WEBSOCKET-RSV") { events(bytes) }
    end
    [3, 4, 5, 6, 7, 0xb, 0xc, 0xd, 0xe, 0xf].each do |opcode|
      assert_rule("WEBSOCKET-OPCODE") { events(frame(opcode, "")) }
    end
  end

  # RFC 6455 5.1.
  def test_mask
    assert_rule("WEBSOCKET-MASK") { events(WS.append(binary(""), WS::TEXT, "x", true)) }
    error = assert_rule("WEBSOCKET-MASK") { events(frame(WS::TEXT, "x"), decoder: Decoder.new(1000, false)) }

    assert_equal "websocket: frame with a mask", error.message
  end

  def test_control_frames
    assert_rule("WEBSOCKET-CONTROL-FRAGMENTED") { events(frame(WS::PING, "", fin: false)) }
    assert_rule("WEBSOCKET-CONTROL-FRAGMENTED") { events(frame(WS::CLOSE, "", fin: false)) }
    assert_rule("WEBSOCKET-CONTROL-LENGTH") { events(frame(WS::PING, "x" * 126)) }
    assert_equal [[Decoder::PING_FRAME, "x" * 125]], events(frame(WS::PING, "x" * 125))
  end

  # RFC 6455 5.2: the minimal number of bytes.
  def test_payload_length_encoding
    assert_rule("WEBSOCKET-LENGTH") { events(hex("82 fe 00 7d") + KEY + ("x" * 125)) }
    assert_rule("WEBSOCKET-LENGTH") { events(hex("82 ff 00 00 00 00 00 00 ff ff") + KEY) }
    assert_rule("WEBSOCKET-LENGTH") { events(hex("82 ff 80 00 00 00 00 01 00 00") + KEY) }
  end

  def test_continuation
    assert_rule("WEBSOCKET-CONTINUATION") { events(frame(WS::CONTINUATION, "x")) }
    assert_rule("WEBSOCKET-CONTINUATION") { events(frame(WS::TEXT, "a", fin: false) + frame(WS::TEXT, "b")) }
    assert_rule("WEBSOCKET-CONTINUATION") { events(frame(WS::TEXT, "a", fin: false) + frame(WS::BINARY, "b", fin: false)) }
    assert_rule("WEBSOCKET-CONTINUATION") { events(frame(WS::TEXT, "a") + frame(WS::CONTINUATION, "b")) }
  end

  def test_text_that_is_not_utf8
    assert_rule("WEBSOCKET-UTF8") { events(frame(WS::TEXT, "\xff".b)) }
    assert_rule("WEBSOCKET-UTF8") { events(frame(WS::TEXT, "caf\xC3".b)) }
    assert_rule("WEBSOCKET-UTF8") { events(frame(WS::TEXT, "\xC3".b, fin: false) + frame(WS::CONTINUATION, "(".b)) }
    assert_equal [[Decoder::BINARY_MESSAGE, "\xff".b]], events(frame(WS::BINARY, "\xff".b))
  end

  def test_message_size_limit
    decoder = Decoder.new(10)

    assert_equal [[Decoder::BINARY_MESSAGE, "x" * 10]], events(frame(WS::BINARY, "x" * 10), decoder: decoder)
    assert_rule("WEBSOCKET-MESSAGE-LENGTH") { events(frame(WS::BINARY, "x" * 11), decoder: Decoder.new(10)) }
    assert_rule("WEBSOCKET-MESSAGE-LENGTH") do
      events(frame(WS::BINARY, "x" * 6, fin: false) + frame(WS::CONTINUATION, "x" * 5), decoder: Decoder.new(10))
    end
    # The limit is checked on the header, before the payload arrives.
    assert_rule("WEBSOCKET-MESSAGE-LENGTH") { events(hex("82 ff 00 00 00 00 7f ff ff ff"), decoder: Decoder.new(10)) }
    assert_equal [[Decoder::PING_FRAME, "x" * 100]], events(frame(WS::PING, "x" * 100), decoder: Decoder.new(10))
  end

  def test_close_code_for
    assert_equal 1007, Decoder.close_code_for("WEBSOCKET-UTF8")
    assert_equal 1009, Decoder.close_code_for("WEBSOCKET-MESSAGE-LENGTH")
    %w[WEBSOCKET-RSV WEBSOCKET-OPCODE WEBSOCKET-MASK WEBSOCKET-CONTROL-FRAGMENTED WEBSOCKET-CONTROL-LENGTH WEBSOCKET-LENGTH
       WEBSOCKET-CONTINUATION WEBSOCKET-CLOSE].each do |rule|
      assert_equal 1002, Decoder.close_code_for(rule)
    end
  end

  def test_mask_of_each_length
    (0..9).each do |length|
      payload = Array.new(length) { |i| i + 1 }.pack("C*")
      masked = payload.dup
      WS.mask(masked, 0, length, KEY, 0)

      assert_equal payload.bytes.each_with_index.map { |byte, i| byte ^ KEY.getbyte(i % 4) }, masked.bytes
      WS.mask(masked, 0, length, KEY, 0)

      assert_equal payload, masked
    end
  end

  def test_many_messages_keep_the_buffer_small
    decoder = Decoder.new
    message = frame(WS::TEXT, "x" * 1000)
    200.times do
      decoder.feed(message)

      assert_equal Decoder::TEXT_MESSAGE, decoder.next_event
      assert_equal Decoder::NONE, decoder.next_event
    end
    assert_operator decoder.instance_variable_get(:@buffer).bytesize, :<=, message.bytesize
  end

  def test_append_does_not_change_the_payload
    payload = "Hello".freeze
    frame(WS::TEXT, payload)

    assert_equal "Hello", payload
  end

  def test_loads_the_codec_and_the_error
    loaded = IO.popen([RbConfig.ruby, "-I", File.expand_path("../../lib", __dir__), "-e", <<~RUBY], &:read)
      before = $LOADED_FEATURES.dup
      require "tana/websocket/decoder"
      puts ($LOADED_FEATURES - before).map { |path| File.basename(path) }.sort
    RUBY

    assert_equal ["decoder.rb", "error.rb", "websocket.rb"], loaded.split("\n")
  end
end
