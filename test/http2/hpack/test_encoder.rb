require "support/hpack_helper"

class TestEncoder < Minitest::Test
  include HPACKTest

  Encoder = Tana::HTTP2::HPACK::Encoder
  Decoder = Tana::HTTP2::HPACK::Decoder

  def integer(value, prefix_bits, flags)
    out = binary("")
    Encoder.new.send(:integer, out, value, prefix_bits, flags)
    unhex(out)
  end

  def string(value, huffman)
    out = binary("")
    Encoder.new(huffman: huffman).send(:string, out, value)
    out
  end

  # RFC 7541 C.1
  def test_integers
    assert_equal "0a", integer(10, 5, 0)
    assert_equal "1f9a0a", integer(1337, 5, 0)
    assert_equal "2a", integer(42, 8, 0)
    assert_equal "ea", integer(10, 5, 0xe0)
    assert_equal "1e", integer(30, 5, 0)
    assert_equal "1f00", integer(31, 5, 0)
    assert_equal "ff00", integer(127, 7, 0x80)
    assert_equal "ff01", integer(128, 7, 0x80)
    assert_equal "1fe0ffffff0f", integer(0xffffffff, 5, 0)
  end

  # RFC 7541 5.2
  def test_strings
    assert_equal "0a637573746f6d2d6b6579", unhex(string("custom-key", false))
    assert_equal "8825a849e95ba97d7f", unhex(string("custom-key", true))
    assert_equal "02fffe", unhex(string("\xff\xfe".b, true))
    assert_equal "05636166c3a9", unhex(string("café", false))
    assert_equal Encoding::BINARY, string("café", false).encoding
  end

  # RFC 7541 C.3
  def test_requests_without_huffman
    encoder = Encoder.new(huffman: false)

    assert_encoded(encoder, REQUEST_1, "828684410f7777772e6578616d706c652e636f6d", REQUEST_TABLE_1, 57)
    assert_encoded(encoder, REQUEST_2, "828684be58086e6f2d6361636865", REQUEST_TABLE_2, 110)
    assert_encoded(
      encoder, REQUEST_3, "828785bf400a637573746f6d2d6b65790c637573746f6d2d76616c7565", REQUEST_TABLE_3, 164,
    )
  end

  # RFC 7541 C.4
  def test_requests_with_huffman
    encoder = Encoder.new

    assert_encoded(encoder, REQUEST_1, "828684418cf1e3c2e5f23a6ba0ab90f4ff", REQUEST_TABLE_1, 57)
    assert_encoded(encoder, REQUEST_2, "828684be5886a8eb10649cbf", REQUEST_TABLE_2, 110)
    assert_encoded(encoder, REQUEST_3, "828785bf408825a849e95ba97d7f8925a849e95bb8e8b4bf", REQUEST_TABLE_3, 164)
  end

  # RFC 7541 C.5
  def test_responses_without_huffman
    encoder = Encoder.new(max_table_size: 256, huffman: false)

    assert_encoded(
      encoder, RESPONSE_1,
      "4803333032580770726976617465611d4d6f6e2c203231204f637420323031332032303a31333a323120474d54" \
      "6e1768747470733a2f2f7777772e6578616d706c652e636f6d",
      RESPONSE_TABLE_1, 222,
    )
    assert_encoded(encoder, RESPONSE_2, "4803333037c1c0bf", RESPONSE_TABLE_2, 222)
    # RFC 7541 C.5 response 3 with set-cookie never-indexed (RFC 7541 7.1.3).
    response_table_3_unindexed = [
      ["content-encoding", "gzip"],
      ["date", "Mon, 21 Oct 2013 20:13:22 GMT"],
      [":status", "307"],
      ["location", "https://www.example.com"],
    ]
    assert_encoded(
      encoder, RESPONSE_3,
      "88c1611d4d6f6e2c203231204f637420323031332032303a31333a323220474d54c05a04677a69701f2838666f6f" \
      "3d4153444a4b48514b425a584f5157454f50495541585157454f49553b206d61782d6167653d333630303b2076" \
      "657273696f6e3d31",
      response_table_3_unindexed, 222,
    )
  end

  # RFC 7541 C.6
  def test_responses_with_huffman
    encoder = Encoder.new(max_table_size: 256)

    assert_encoded(
      encoder, RESPONSE_1,
      "488264025885aec3771a4b6196d07abe941054d444a8200595040b8166e082a62d1bff6e919d29ad171863c78f" \
      "0b97c8e9ae82ae43d3",
      RESPONSE_TABLE_1, 222,
    )
    assert_encoded(encoder, RESPONSE_2, "4883640effc1c0bf", RESPONSE_TABLE_2, 222)
    # RFC 7541 C.6 response 3 with set-cookie never-indexed (RFC 7541 7.1.3).
    response_table_3_unindexed = [
      ["content-encoding", "gzip"],
      ["date", "Mon, 21 Oct 2013 20:13:22 GMT"],
      [":status", "307"],
      ["location", "https://www.example.com"],
    ]
    assert_encoded(
      encoder, RESPONSE_3,
      "88c16196d07abe941054d444a8200595040b8166e084a62d1bffc05a839bd9ab1f28ad94e7821dd7f2e6c7b335df" \
      "dfcd5b3960d5af27087f3672c1ab270fb5291f9587316065c003ed4ee5b1063d5007",
      response_table_3_unindexed, 222,
    )
  end

  # RFC 7541 6.2.3 and 7.1.3
  def test_never_indexed_literals
    encoder = Encoder.new(huffman: false)

    assert_encoded(encoder, [["authorization", "Basic YQ=="]], "1f080a42617369632059513d3d", [], 0)
    assert_encoded(encoder, [["cookie", "a=b"]], "1f1103613d62", [], 0)
    assert_encoded(encoder, [["cookie", "a=b"]], "1f1103613d62", [], 0)
    assert_encoded(encoder, [["set-cookie", "a=b"]], "1f2803613d62", [], 0)
    assert_encoded(encoder, [["authorization", ""]], "97", [], 0)
  end

  def test_an_entry_larger_than_the_table_is_not_indexed
    encoder = Encoder.new(max_table_size: 40, huffman: false)

    assert_encoded(encoder, [["x-big", "0123"]], "0005782d6269670430313233", [], 0)
    assert_encoded(encoder, [["etag", "01234567"]], "0f13083031323334353637", [], 0)
    assert_encoded(encoder, [["x-a", "b"]], "4003782d610162", [["x-a", "b"]], 36)
    assert_encoded(encoder, [["x-a", "c"]], "7e0163", [["x-a", "c"]], 36)
  end

  def test_a_value_stays_raw_when_the_huffman_form_is_longer
    assert_encoded(Encoder.new, [["x-b", "\xff\xfe".b]], "4083f2b47f02fffe", [["x-b", "\xff\xfe".b]], 37)
  end

  def test_static_entries_with_a_value
    encoder = Encoder.new(huffman: false)

    assert_equal "88", unhex(encode(encoder, [[":status", "200"]]))
    assert_equal "8e", unhex(encode(encoder, [[":status", "500"]]))
    assert_equal "90", unhex(encode(encoder, [["accept-encoding", "gzip, deflate"]]))
    assert_equal "4803323031", unhex(encode(encoder, [[":status", "201"]]))
  end

  def test_utf8_is_written_as_bytes
    encoder = Encoder.new(huffman: false)
    decoder = Decoder.new
    wire = encode(encoder, [["x-name", "café"]])

    assert_equal Encoding::BINARY, wire.encoding
    assert wire.end_with?("café".b)
    assert_equal [["x-name", "café".b]], pairs(decode(decoder, wire))

    text = "日本語 ✓ ünïcödé"
    encoder = Encoder.new
    decoder = Decoder.new
    wire = encode(encoder, [["x-text", text], ["x-bytes", "\x00\xff\x80".b]])

    assert_equal [["x-text", text.b], ["x-bytes", "\x00\xff\x80".b]], pairs(decode(decoder, wire))
    assert_equal "bf", unhex(encode(encoder, [["x-text", text]]))
    assert_equal [["x-text", text.b]], pairs(decode(decoder, "bf"))
  end

  # RFC 7541 4.2 and 6.3
  def test_size_updates
    encoder = Encoder.new
    encode(encoder, [["x-a", "b"]])
    encoder.max_table_size = 0
    encoder.max_table_size = 256

    assert_equal "203fe10182", unhex(encode(encoder, [[":method", "GET"]]))
    assert_equal [], entries(encoder.table)
    assert_equal "82", unhex(encode(encoder, [[":method", "GET"]]))

    encoder.max_table_size = 8192
    assert_equal 4096, encoder.table.capacity
    assert_equal "3fe11f82", unhex(encode(encoder, [[":method", "GET"]]))

    encoder.max_table_size = 8192
    assert_equal "82", unhex(encode(encoder, [[":method", "GET"]]))

    encoder.max_table_size = 100
    assert_equal "3f4582", unhex(encode(encoder, [[":method", "GET"]]))
  end

  def test_round_trips_with_size_changes
    encoder = Encoder.new
    decoder = Decoder.new
    lists = [
      [[":status", "200"], ["content-type", "application/json"], ["content-length", "17"], ["x-request-id", "a1b2c3"]],
      [[":status", "200"], ["content-type", "application/json"], ["content-length", "42"], ["x-request-id", "d4e5f6"]],
      [[":status", "404"], ["content-type", "application/problem+json"], ["vary", "accept"]],
      [[":status", "101"], ["sec-websocket-protocol", "chat"], ["authorization", "Bearer token"]],
    ]
    sizes = [4096, 4096, 64, 4096]
    lists.each_with_index do |fields, i|
      encoder.max_table_size = sizes[i]
      decoder.max_table_size = sizes[i]

      assert_equal fields, pairs(decode(decoder, encode(encoder, fields)))
      assert_equal entries(encoder.table), entries(decoder.table)
    end
  end

  def test_field_at_matches_field_encoding
    encoder_field = Encoder.new
    encoder_block = Encoder.new
    lists = [
      [[":status", "200"], ["content-type", "text/plain"], ["x-custom", "café"], ["authorization", "Bearer tok"]],
      [[":status", "200"], ["content-type", "text/plain"], ["x-custom", "café"], ["authorization", "Bearer tok"]],
      [[":status", "404"], ["content-type", "application/json"], ["x-other", "value"]],
    ]
    lists.each do |fields|
      expected = encode(encoder_field, fields)
      block = Tana::HTTP2::HPACK::Block.new
      fields.each { |name, value| block.add_strings(name, value) }
      actual = binary("")
      encoder_block.start(actual)
      i = 0
      while i < block.count
        encoder_block.field_at(actual, block, i)
        i += 1
      end

      assert_equal expected, actual
      assert_equal entries(encoder_field.table), entries(encoder_block.table)
    end
  end
end
