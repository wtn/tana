require "test_helper"
require "tana/testing/transport"
require "tana/websocket/deflate"

class TestWebSocketDeflate < Minitest::Test
  include TanaTest

  WS = Tana::WebSocket
  Deflate = Tana::WebSocket::Deflate
  Decoder = Tana::WebSocket::Decoder
  KEY = "\x37\xfa\x21\x3d".b.freeze
  BOTH = "permessage-deflate; server_no_context_takeover; client_no_context_takeover".freeze
  # chrome-websocket.txt
  CHROME = "permessage-deflate; client_max_window_bits".freeze

  def test_quote_beyond_parameter_limit
    value = '"a long parameter"'.b
    assert_equal value.bytesize, Deflate.skip_value(value, 0, value.bytesize)
    assert_rule("WEBSOCKET-EXTENSIONS") { Deflate.skip_value(value, 0, value.bytesize - 1) }
  end

  def response_value(offer)
    extension = Deflate.negotiate(offer)
    extension&.response_value
  end

  def test_negotiate
    assert_equal BOTH, response_value(CHROME)
    assert_equal BOTH, response_value("permessage-deflate")
    assert_equal BOTH, response_value("permessage-deflate; client_no_context_takeover; server_no_context_takeover")
    assert_equal BOTH, response_value("permessage-deflate;client_max_window_bits=10")
    assert_equal "#{BOTH}; server_max_window_bits=10", response_value("permessage-deflate; server_max_window_bits=10")
    assert_equal "#{BOTH}; server_max_window_bits=15", response_value("permessage-deflate; server_max_window_bits=15; client_max_window_bits")
    assert_equal "#{BOTH}; server_max_window_bits=10", response_value("permessage-deflate; server_max_window_bits=\"10\"")
    assert_nil Deflate.negotiate(nil)
    assert_nil response_value("x-webkit-deflate-frame")
    assert_nil response_value("other; a=1, another")
  end

  # RFC 7692 section 5: the first offer that the server supports.
  def test_negotiate_takes_the_first_usable_offer
    assert_equal BOTH, response_value("other, permessage-deflate; client_max_window_bits, permessage-deflate")
    assert_equal "#{BOTH}; server_max_window_bits=12",
      response_value("permessage-deflate; server_max_window_bits=8, permessage-deflate; server_max_window_bits=12")
    assert_equal BOTH, response_value("permessage-deflate; bogus, permessage-deflate")
  end

  # RFC 7692 section 7: an offer is declined for a parameter that is
  # not defined, has an invalid value, or occurs twice.
  def test_declined_offers
    [
      "permessage-deflate; bogus", "permessage-deflate; server_max_window_bits", "permessage-deflate; server_max_window_bits=16",
      "permessage-deflate; server_max_window_bits=8", "permessage-deflate; server_max_window_bits=010",
      "permessage-deflate; server_max_window_bits=1x", "permessage-deflate; client_max_window_bits=7",
      "permessage-deflate; client_max_window_bits=16", "permessage-deflate; server_no_context_takeover=1",
      "permessage-deflate; client_no_context_takeover; client_no_context_takeover",
      "Permessage-Deflate",
    ].each do |offer|
      assert_nil response_value(offer), offer
    end
  end

  def test_extensions_outside_the_grammar
    ["", ",", "permessage-deflate,", "permessage-deflate;", "permessage-deflate; =1", "a b", "permessage-deflate; x=\"1"].each do |offer|
      assert_rule("WEBSOCKET-EXTENSIONS") { Deflate.negotiate(offer) }
    end
  end

  # RFC 7692 7.2.3.1.
  def test_rfc_example
    extension = Deflate.negotiate("permessage-deflate")
    compressed = hex("f2 48 cd c9 c9 07 00")

    assert_equal compressed, extension.deflate("Hello")
    assert_equal compressed, extension.deflate("Hello")
    assert_equal "Hello", extension.inflate(compressed, 100)
    assert_equal hex("c1 07 f2 48 cd c9 c9 07 00"), WS.append_compressed(binary(""), WS::TEXT, compressed)
  end

  def test_final_block_followed_by_more_messages
    extension = Deflate.negotiate("permessage-deflate")
    assert_equal "Hello", extension.inflate(hex("f3 48 cd c9 c9 07 00 00"), 100)
    assert_equal "Hello", extension.inflate(hex("f2 48 cd c9 c9 07 00"), 100)
    assert_equal "Hello", extension.inflate(hex("f2 00 11 00 00"), 100)
  end

  # RFC 7692 7.2.3.3: a DEFLATE block with no compression.
  def test_stored_block
    extension = Deflate.negotiate("permessage-deflate")

    assert_equal "Hello", extension.inflate(hex("00 05 00 fa ff 48 65 6c 6c 6f 00"), 100)
  end

  def test_round_trip
    extension = Deflate.negotiate("permessage-deflate")
    ["", "x", "café au lait".b, "x" * 200_000, Random.new(3).bytes(70_000)].each do |message|
      compressed = extension.deflate(message)

      assert_equal message.b, extension.inflate(compressed, message.bytesize)
      assert_equal Encoding::BINARY, compressed.encoding
    end
    assert_operator extension.deflate("x" * 200_000).bytesize, :<, 1000
  end

  def test_window_bits
    extension = Deflate.negotiate("permessage-deflate; server_max_window_bits=9")
    message = Random.new(5).bytes(600) * 30

    assert_equal 9, extension.server_window_bits
    assert_equal message, Deflate.negotiate("permessage-deflate").inflate(extension.deflate(message), message.bytesize)
    assert_equal 15, Deflate.negotiate("permessage-deflate").server_window_bits
  end

  def test_inflate_limit
    extension = Deflate.negotiate("permessage-deflate")
    bomb = extension.deflate("\0" * 5_000_000)

    assert_operator bomb.bytesize, :<, 10_000
    assert_equal 5_000_000, extension.inflate(bomb, 5_000_000).bytesize
    assert_rule("WEBSOCKET-MESSAGE-LENGTH") { extension.inflate(bomb, 1_048_576) }
  end

  # The connection ends after such a message, so the extension is
  # not used again.
  def test_data_that_does_not_inflate
    extension = Deflate.negotiate("permessage-deflate")

    assert_rule("WEBSOCKET-DEFLATE") { extension.inflate("\xff\xff\xff\xff".b, 100) }
  end

  # A client that keeps its window between messages (no
  # client_no_context_takeover in its compressor): the second message
  # refers to the first. RFC 7692 7.2.3.2.
  def test_inflate_with_context_takeover_by_the_client
    extension = Deflate.negotiate("permessage-deflate")

    assert_equal "Hello", extension.inflate(hex("f2 48 cd c9 c9 07 00"), 100)
    assert_equal "Hello", extension.inflate(hex("f2 00 11 00 00"), 100)
    assert_equal "Hello", extension.inflate(hex("f2 48 cd c9 c9 07 00"), 100)
  end

  def test_deflate_threshold
    extension = Deflate.negotiate("permessage-deflate")

    refute extension.deflate?(63)
    assert extension.deflate?(64)
    refute Tana::WebSocket::Extension.new.deflate?(1000)
  end

  def compressed_frame(opcode, payload, fin: true)
    frame = WS.append_masked(binary(""), opcode, payload, fin, KEY)
    frame.setbyte(0, frame.getbyte(0) | 0x40)
    frame
  end

  def test_decoder_takes_the_compressed_bit_with_compression_on
    decoder = Decoder.new
    decoder.compression = true
    decoder.feed(compressed_frame(WS::TEXT, hex("f2 48 cd c9 c9 07 00")) + WS.append_masked(binary(""), WS::TEXT, "plain", true, KEY))

    assert_equal Decoder::TEXT_MESSAGE, decoder.next_event
    assert decoder.compressed
    assert_equal hex("f2 48 cd c9 c9 07 00"), decoder.payload
    assert_equal Decoder::TEXT_MESSAGE, decoder.next_event
    refute decoder.compressed
    assert_equal "plain", decoder.payload
  end

  # RFC 7692 section 6: the bit is on the first fragment alone, and
  # control frames are not compressed.
  def test_compressed_bit_rules
    decoder = Decoder.new
    decoder.compression = true
    bytes = compressed_frame(WS::TEXT, hex("f2 48 cd"), fin: false) + WS.append_masked(binary(""), WS::CONTINUATION, hex("c9 c9 07 00"), true, KEY)
    bytes.byteslice(0, bytes.bytesize - 1).each_byte do |byte|
      decoder.feed(byte.chr)
      assert_equal Decoder::NONE, decoder.next_event
    end
    decoder.feed(bytes.byteslice(-1, 1))

    assert_equal Decoder::TEXT_MESSAGE, decoder.next_event
    assert decoder.compressed
    assert_equal hex("f2 48 cd c9 c9 07 00"), decoder.payload
    [compressed_frame(WS::PING, ""), compressed_frame(WS::CLOSE, ""),
     WS.append_masked(binary(""), WS::TEXT, "a", false, KEY) + compressed_frame(WS::CONTINUATION, "b")].each do |bytes|
      decoder = Decoder.new
      decoder.compression = true
      decoder.feed(bytes)
      assert_rule("WEBSOCKET-RSV") { decoder.next_event }
    end
    decoder = Decoder.new
    decoder.feed(compressed_frame(WS::TEXT, "x"))
    assert_rule("WEBSOCKET-RSV") { decoder.next_event }
  end

  def accept(chunks, offer: CHROME, max: 1_048_576)
    @transport = Tana::Testing::Transport.new(chunks)
    request = Tana::Testing.request(@transport, "CONNECT", "/cable", [[":protocol", "websocket"], ["sec-websocket-version", "13"], ["sec-websocket-extensions", offer]])
    Tana::Response.new(@transport, false).accept_websocket(request, nil, max, Deflate.negotiate(request["sec-websocket-extensions"]))
  end

  def test_connection_reads_compressed_and_plain_messages
    client = Deflate.negotiate("permessage-deflate")
    socket = accept([
      compressed_frame(WS::TEXT, client.deflate("café au lait")), WS.append_masked(binary(""), WS::TEXT, "plain", true, KEY),
      compressed_frame(WS::BINARY, client.deflate("\x00\xff".b * 1000)),
    ])

    assert_equal BOTH, @transport["sec-websocket-extensions"]
    assert_equal "café au lait", socket.read
    assert_predicate socket, :text?
    assert_equal Encoding::UTF_8, socket.read.tap { |message| assert_equal "plain", message }.encoding
    assert_equal "\x00\xff".b * 1000, socket.read
    refute_predicate socket, :text?
  end

  def test_connection_writes_long_messages_compressed
    socket = accept([])
    socket.write("short")
    socket.write("long " * 100)
    socket.ping("p" * 100)
    decoder = Decoder.new(1_048_576, false)
    decoder.compression = true
    decoder.feed(@transport.body)
    client = Deflate.negotiate("permessage-deflate")

    assert_equal Decoder::TEXT_MESSAGE, decoder.next_event
    refute decoder.compressed
    assert_equal "short", decoder.payload
    assert_equal Decoder::TEXT_MESSAGE, decoder.next_event
    assert decoder.compressed
    assert_equal "long " * 100, client.inflate(decoder.payload, 1000)
    assert_equal Decoder::PING_FRAME, decoder.next_event
    assert_operator @transport.body.bytesize, :<, 200
  end

  # 8 threads call enqueue on one connection, part of the time with
  # no send window. The frame is built with the write mutex held, so
  # the deflater compresses one message at a time and each message
  # inflates to what one thread sent.
  def test_enqueue_from_several_threads_with_deflate
    socket = accept([])
    @transport.window = 5_000
    threads = Array.new(8) do |t|
      Thread.new do
        50.times do |i|
          assert socket.enqueue("thread #{t} message #{i} " + ("#{t}#{i} " * (50 + i)))
          Thread.pass
        end
      end
    end
    threads.each(&:join)
    @transport.window = 10_000_000
    # The thread that reads sends the held bytes, then finds the end.
    assert_nil socket.read
    decoder = Decoder.new(1_048_576, false)
    decoder.compression = true
    decoder.feed(@transport.body)
    client = Deflate.negotiate("permessage-deflate")
    messages = []
    while decoder.next_event == Decoder::TEXT_MESSAGE
      assert decoder.compressed
      messages << client.inflate(decoder.payload, 100_000)
    end
    expected = Array.new(8) { |t| Array.new(50) { |i| "thread #{t} message #{i} " + ("#{t}#{i} " * (50 + i)) } }.flatten

    assert_equal expected.sort, messages.sort
    # The messages of one thread keep their order.
    8.times do |t|
      mine = messages.select { |message| message.start_with?("thread #{t} ") }

      assert_equal expected.select { |message| message.start_with?("thread #{t} ") }, mine
    end
  end

  def test_connection_errors
    client = Deflate.negotiate("permessage-deflate")
    {
      compressed_frame(WS::TEXT, client.deflate("\xff".b)) => ["WEBSOCKET-UTF8", 1007],
      compressed_frame(WS::TEXT, "\xff\xff\xff\xff".b) => ["WEBSOCKET-DEFLATE", 1007],
      compressed_frame(WS::BINARY, client.deflate("x" * 2000)) => ["WEBSOCKET-MESSAGE-LENGTH", 1009],
    }.each do |bytes, (rule, code)|
      socket = accept([bytes], max: 1000)

      assert_nil socket.read
      assert_equal [rule, code], [socket.error, socket.close_code]
      assert_predicate @transport, :ended?
    end
  end

  def test_no_extension_refuses_the_compressed_bit
    @transport = Tana::Testing::Transport.new([compressed_frame(WS::TEXT, hex("f2 48 cd c9 c9 07 00"))])
    request = Tana::Testing.request(@transport, "CONNECT", "/cable", [[":protocol", "websocket"], ["sec-websocket-version", "13"]])
    socket = Tana::Response.new(@transport, false).accept_websocket(request)

    assert_nil @transport["sec-websocket-extensions"]
    assert_nil socket.read
    assert_equal "WEBSOCKET-RSV", socket.error
  end

  def test_the_codec_loads_no_zlib
    loaded = IO.popen([RbConfig.ruby, "-I", File.expand_path("../../lib", __dir__), "-e", <<~RUBY], &:read)
      require "tana/response"
      puts defined?(Zlib).inspect
      require "tana/websocket/deflate"
      puts defined?(Zlib).inspect
    RUBY

    assert_equal ["nil", "\"constant\""], loaded.split("\n")
  end

  def test_extension_offer_has_a_length_limit
    offer = "permessage-deflate"
    assert Tana::WebSocket::Deflate.negotiate("#{offer}, #{"x" * (1024 - offer.bytesize - 2)}")
    error = assert_raises(Tana::Error) { Tana::WebSocket::Deflate.negotiate("#{offer}, #{"x" * 1024}") }
    assert_equal "WEBSOCKET-EXTENSIONS", error.rule
  end

  def test_inflate_rejects_truncated_stored_block
    deflate = Deflate.negotiate("permessage-deflate")
    assert_rule("WEBSOCKET-DEFLATE") do
      deflate.inflate("\x00\x10\x00\xef\xffHELLO".b, 1024)
    end
  ensure
    deflate&.close
  end

  def test_inflate_rejects_trailing_garbage_after_bfinal_block
    deflate = Deflate.negotiate("permessage-deflate")
    assert_rule("WEBSOCKET-DEFLATE") do
      deflate.inflate("\x03\x00\xff\xffTRAILING_GARBAGE".b, 1024)
    end
  ensure
    deflate&.close
  end

  def test_negotiate_enforces_extension_param_grammar_and_quoted_bits
    assert_rule("WEBSOCKET-EXTENSIONS") { Deflate.negotiate("foo; bar=") }
    assert_rule("WEBSOCKET-EXTENSIONS") { Deflate.negotiate('foo; bar=12"baz"') }
    quoted_ext = Deflate.negotiate('permessage-deflate; server_max_window_bits="12"')
    refute_nil quoted_ext, "Deflate.negotiate rejected valid quoted server_max_window_bits=\"12\""
  ensure
    quoted_ext&.close
  end

  def test_negotiate_accepts_quoted_string_extension_parameters
    assert_equal BOTH, response_value('other; param="a b", permessage-deflate')
    assert_equal BOTH, response_value('other; param="", permessage-deflate')
    assert_equal BOTH, response_value('other; param="a\"b;c,d", permessage-deflate')
    assert_nil response_value('permessage-deflate; unknown="a b"')
    assert_rule("WEBSOCKET-EXTENSIONS") { Deflate.negotiate('other; param="ab"cd, permessage-deflate') }
  end
end
