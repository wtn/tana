require "support/captures_helper"
require "tana/websocket"
require "tana/websocket/decoder"

# chrome-websocket.txt: headless Chrome 158 opens a WebSocket through
# HAProxy 3.5.0, which sends Tana an extended CONNECT request
# (RFC 8441). capture.rb writes the file.
class TestWebSocketCaptures < Minitest::Test
  include CapturesTest

  Decoder = Tana::WebSocket::Decoder

  def tunnel
    @tunnel ||= replay("chrome-websocket").requests.find { |request| request.fields[":method"] == "CONNECT" }
  end

  def test_extended_connect_from_haproxy
    fields = tunnel.fields

    assert_equal "websocket", fields[":protocol"]
    assert_equal "/cable", fields[":path"]
    assert_equal "https", fields[":scheme"]
    assert_equal "127.0.0.1:47381", fields[":authority"]
    assert_equal "13", fields["sec-websocket-version"]
    assert_equal "http://127.0.0.1:47381", fields["origin"]
    assert_match(/\A[A-Za-z0-9+\/]{22}==\z/, fields["sec-websocket-key"])
    assert_equal "permessage-deflate; client_max_window_bits", fields["sec-websocket-extensions"]
    assert_nil fields["upgrade"]
    assert_nil fields["connection"]
    assert_nil fields["host"]
    fields.check
  end

  # Chrome masks each frame, sends a 200000-byte text message as three
  # fragments, and closes with the code and the reason of the page.
  def test_frames_of_chrome
    decoder = Decoder.new(1_048_576, true)
    decoder.feed(tunnel.data)
    events = []
    while (event = decoder.next_event) != Decoder::NONE
      events << (event == Decoder::CLOSE_FRAME ? [:close, decoder.close_code, decoder.payload] : [event, decoder.payload])
    end

    assert_equal [Decoder::TEXT_MESSAGE, "café au lait"], events[0]
    assert_equal [Decoder::BINARY_MESSAGE, "\x00\xff\xfe".b], events[1]
    assert_equal [Decoder::TEXT_MESSAGE, "x" * 200_000], events[2]
    assert_equal [Decoder::TEXT_MESSAGE, ""], events[3]
    assert_equal [:close, 1000, "done"], events[4]
    assert_equal 5, events.length
  end

  # [first byte, payload length] of each frame in the capture.
  def test_fragment_sizes
    data = tunnel.data
    frames = []
    position = 0
    while position < data.bytesize
      first = data.getbyte(position)
      length = data.getbyte(position + 1) & 0x7f
      head = 2
      if length == 126
        length = data.byteslice(position + 2, 2).unpack1("n")
        head = 4
      elsif length == 127
        length = data.byteslice(position + 2, 8).unpack1("Q>")
        head = 10
      end
      assert_equal 0x80, data.getbyte(position + 1) & 0x80
      frames << [first, length]
      position += head + 4 + length
    end

    assert_equal [[0x81, 13], [0x82, 3], [0x01, 130_984], [0x00, 16], [0x80, 69_000], [0x81, 0], [0x88, 6]], frames
  end
end
