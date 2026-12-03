require "support/hpack_helper"

class TestDecoder < Minitest::Test
  include HPACKTest

  Decoder = Tana::HTTP2::HPACK::Decoder

  def test_indexed_fields_preserve_ranges_across_static_and_dynamic_entries
    decoder = Decoder.new
    encoder = Tana::HTTP2::HPACK::Encoder.new
    fields = Array.new(78) { |i| ["x-#{i}", "v#{i}"] }
    fields << ["content-type", "text/plain"] << ["x-empty", ""]
    decode(decoder, encode(encoder, fields))
    indexed = [[":method", "GET"], [":path", "/"], [":scheme", "https"], *fields.reverse]
    block = decode(decoder, encode(encoder, indexed))
    assert_equal indexed, pairs(block)
    assert_equal indexed.sum { |k, v| k.bytesize + v.bytesize + 32 }, block.size
    assert_equal(-1, block.name_offset(0))
    assert_equal(-1, block.name_offset(4))
    assert_equal 0, block.value_length(3)
  end

  def integer(wire, prefix_bits)
    decoder = Decoder.new
    decoder.instance_variable_set(:@input, hex(wire))
    decoder.instance_variable_set(:@position, 0)
    decoder.instance_variable_set(:@stop, wire.delete(" ").length / 2)
    value = decoder.send(:integer, prefix_bits)
    assert_equal wire.delete(" ").length / 2, decoder.instance_variable_get(:@position)
    value
  end

  # RFC 7541 C.1
  def test_integers
    assert_equal 10, integer("0a", 5)
    assert_equal 1337, integer("1f9a0a", 5)
    assert_equal 42, integer("2a", 8)
    assert_equal 10, integer("ea", 5)
    assert_equal 128, integer("ff01", 7)
    assert_equal 0xffffffff, integer("1fe0ffffff0f", 5)
    assert_equal 31, integer("1f8000", 5)
  end

  def test_integer_errors
    assert_rule("HPACK-INTEGER-RANGE") { integer("1fe1ffffff0f", 5) }
    assert_rule("HPACK-INTEGER-LENGTH") { integer("1f80808080808000", 5) }
    assert_rule("HPACK-INTEGER-TRUNCATED") { integer("1f9a", 5) }
    assert_rule("HPACK-INTEGER-TRUNCATED") { integer("", 5) }
  end

  # RFC 7541 C.2
  def test_field_representations
    assert_decoded(
      Decoder.new, "400a 6375 7374 6f6d 2d6b 6579 0d63 7573 746f 6d2d 6865 6164 6572",
      [["custom-key", "custom-header"]], [["custom-key", "custom-header"]], 55,
    )
    assert_decoded(Decoder.new, "040c 2f73 616d 706c 652f 7061 7468", [[":path", "/sample/path"]], [], 0)
    assert_decoded(Decoder.new, "1008 7061 7373 776f 7264 0673 6563 7265 74", [["password", "secret"]], [], 0)
    assert_decoded(Decoder.new, "82", [[":method", "GET"]], [], 0)
  end

  # RFC 7541 C.3
  def test_requests_without_huffman
    decoder = Decoder.new

    assert_decoded(decoder, "828684410f7777772e6578616d706c652e636f6d", REQUEST_1, REQUEST_TABLE_1, 57)
    assert_decoded(decoder, "828684be58086e6f2d6361636865", REQUEST_2, REQUEST_TABLE_2, 110)
    assert_decoded(
      decoder, "828785bf400a637573746f6d2d6b65790c637573746f6d2d76616c7565", REQUEST_3, REQUEST_TABLE_3, 164,
    )
  end

  # RFC 7541 C.4
  def test_requests_with_huffman
    decoder = Decoder.new

    assert_decoded(decoder, "828684418cf1e3c2e5f23a6ba0ab90f4ff", REQUEST_1, REQUEST_TABLE_1, 57)
    assert_decoded(decoder, "828684be5886a8eb10649cbf", REQUEST_2, REQUEST_TABLE_2, 110)
    assert_decoded(decoder, "828785bf408825a849e95ba97d7f8925a849e95bb8e8b4bf", REQUEST_3, REQUEST_TABLE_3, 164)
  end

  # RFC 7541 C.5
  def test_responses_without_huffman
    decoder = Decoder.new(max_table_size: 256)

    assert_decoded(
      decoder,
      "4803333032580770726976617465611d4d6f6e2c203231204f637420323031332032303a31333a323120474d54" \
      "6e1768747470733a2f2f7777772e6578616d706c652e636f6d",
      RESPONSE_1, RESPONSE_TABLE_1, 222,
    )
    assert_decoded(decoder, "4803333037c1c0bf", RESPONSE_2, RESPONSE_TABLE_2, 222)
    assert_decoded(
      decoder,
      "88c1611d4d6f6e2c203231204f637420323031332032303a31333a323220474d54c05a04677a69707738666f6f" \
      "3d4153444a4b48514b425a584f5157454f50495541585157454f49553b206d61782d6167653d333630303b2076" \
      "657273696f6e3d31",
      RESPONSE_3, RESPONSE_TABLE_3, 215,
    )
  end

  # RFC 7541 C.6
  def test_responses_with_huffman
    decoder = Decoder.new(max_table_size: 256)

    assert_decoded(
      decoder,
      "488264025885aec3771a4b6196d07abe941054d444a8200595040b8166e082a62d1bff6e919d29ad171863c78f" \
      "0b97c8e9ae82ae43d3",
      RESPONSE_1, RESPONSE_TABLE_1, 222,
    )
    assert_decoded(decoder, "4883640effc1c0bf", RESPONSE_2, RESPONSE_TABLE_2, 222)
    assert_decoded(
      decoder,
      "88c16196d07abe941054d444a8200595040b8166e084a62d1bffc05a839bd9ab77ad94e7821dd7f2e6c7b335df" \
      "dfcd5b3960d5af27087f3672c1ab270fb5291f9587316065c003ed4ee5b1063d5007",
      RESPONSE_3, RESPONSE_TABLE_3, 215,
    )
  end

  def test_decodes_a_range_of_the_input_and_appends_to_the_block
    decoder = Decoder.new
    block = Tana::HTTP2::HPACK::Block.new
    input = hex("ffff 82 0003782d610162 ffff")

    assert_equal 2, decoder.decode(input, 2, 8, block)
    assert_equal 1, decoder.decode(hex("84"), 0, 1, block)
    assert_equal [[":method", "GET"], ["x-a", "b"], [":path", "/"]], pairs(block)
  end

  def test_names_and_values_in_the_block
    block = decode(Decoder.new, "82 418cf1e3c2e5f23a6ba0ab90f4ff 0003782d610162 0002796300 008421cfd4c5 0163")

    assert_equal [[":method", "GET"], [":authority", "www.example.com"], ["x-a", "b"], ["yc", ""], ["cookie", "c"]], pairs(block)
    assert_equal [Tana::HTTP2::FieldName::METHOD, Tana::HTTP2::FieldName::AUTHORITY, 0, 0, Tana::HTTP2::FieldName::COOKIE],
      Array.new(block.count) { |i| block.name_id(i) }
    assert_same Tana::HTTP2::FieldName::NAMES[Tana::HTTP2::FieldName::COOKIE], block.name(4)
    assert_equal Encoding::BINARY, block.name(2).encoding
    assert_equal Encoding::BINARY, block.value(1).encoding
    assert_equal (7 + 3 + 32) + (10 + 15 + 32) + (3 + 1 + 32) + (2 + 0 + 32) + (6 + 1 + 32), block.size
  end

  def test_a_literal_name_from_the_field_name_table_is_stored_as_its_id
    decoder = Decoder.new
    decode(decoder, "4009666f72776172646564 0161")
    block = decode(decoder, "be")

    assert_equal [["forwarded", "a"]], pairs(block)
    assert_equal Tana::HTTP2::FieldName.id("forwarded"), block.name_id(0)
    assert_equal(-1, block.name_offset(0))
  end

  # RFC 7541 4.4
  def test_an_entry_larger_than_the_table_empties_the_table
    decoder = Decoder.new(max_table_size: 40)

    assert_decoded(decoder, "4001610162", [["a", "b"]], [["a", "b"]], 34)
    assert_decoded(decoder, "40016109303132333435363738", [["a", "012345678"]], [], 0)
  end

  def test_eviction_keeps_the_newest_entries
    decoder = Decoder.new(max_table_size: 70)

    assert_decoded(decoder, "4001610162 4001630164 4001650166", [["a", "b"], ["c", "d"], ["e", "f"]], [["e", "f"], ["c", "d"]], 68)
    assert_decoded(decoder, "be bf", [["e", "f"], ["c", "d"]], [["e", "f"], ["c", "d"]], 68)
  end

  def test_a_new_entry_may_name_the_entry_it_evicts
    decoder = Decoder.new(max_table_size: 40)
    decode(decoder, "4003782d610162")

    assert_decoded(decoder, "7e0163", [["x-a", "c"]], [["x-a", "c"]], 36)
  end

  def test_the_table_compacts_its_bytes
    decoder = Decoder.new(max_table_size: 200)
    value = "v" * 100
    wire = hex("4003782d6164") + value
    600.times { decode(decoder, wire) }
    block = decode(decoder, "be")

    assert_equal [["x-a", value]], pairs(block)
    assert_operator decoder.table.instance_variable_get(:@bytes).bytesize, :<, 2 * Tana::HTTP2::HPACK::DecoderTable::COMPACT_AT
  end

  def test_the_table_drops_evicted_entries_from_its_arrays
    decoder = Decoder.new(max_table_size: 100)
    1000.times { |i| decode(decoder, hex("4003782d6104") + format("%04d", i)) }

    assert_equal [["x-a", "0999"], ["x-a", "0998"]], entries(decoder.table)
    assert_equal 78, decoder.table.size
    assert_operator decoder.table.instance_variable_get(:@name_ids).length, :<=, Tana::HTTP2::HPACK::DecoderTable::COMPACT_ENTRIES + 2
    assert_equal [["x-a", "0998"]], pairs(decode(decoder, "bf"))
  end

  def test_field_errors
    assert_rule("HPACK-INDEX-ZERO") { decode(Decoder.new, "80") }
    assert_match(/index 62/, assert_rule("HPACK-INDEX-RANGE") { decode(Decoder.new, "be") }.message)
    assert_rule("HPACK-INDEX-RANGE") { decode(Decoder.new, "ff8001") }
    assert_match(/index 63/, assert_rule("HPACK-INDEX-RANGE") { decode(Decoder.new, "7f00 0161") }.message)
    assert_match(/index 70/, assert_rule("HPACK-INDEX-RANGE") { decode(Decoder.new, "1f37 0161") }.message)
    assert_rule("HPACK-INTEGER-TRUNCATED") { decode(Decoder.new, "4001 61") }
    assert_rule("HPACK-STRING-LENGTH") { decode(Decoder.new, "410f 7777") }
    assert_rule("HPACK-HUFFMAN-PADDING") { decode(Decoder.new, "00 811c 00") }
    assert_rule("HPACK-HUFFMAN-EOS") { decode(Decoder.new, "0001 61 861c7fffffffff") }
  end

  # RFC 7541 4.2 and 6.3
  def test_size_updates
    assert_rule("HPACK-UPDATE-LIMIT") { decode(Decoder.new(max_table_size: 256), "3fe103") }
    assert_rule("HPACK-UPDATE-POSITION") { decode(Decoder.new, "82 20") }
    assert_rule("HPACK-UPDATE-COUNT") { decode(Decoder.new, "20 20 20 82") }

    decoder = Decoder.new
    assert_decoded(decoder, "20887689aa6355e580ae16d717", [[":status", "200"], ["server", "nginx/1.15.2"]], [], 0)
    assert_equal 0, decoder.table.capacity

    decoder = Decoder.new
    assert_decoded(decoder, "20 3fe11f 4001610162", [["a", "b"]], [["a", "b"]], 34)
    assert_equal 4096, decoder.table.capacity
    assert_decoded(decoder, "3f11", [], [["a", "b"]], 34)
    assert_equal 48, decoder.table.capacity
  end

  def lowered(size)
    decoder = Decoder.new
    decode(decoder, "4001610162 4001630164")
    decoder.max_table_size = size
    decoder
  end

  # RFC 9113 4.3.1
  def test_a_limit_below_the_table_size_requires_a_size_update
    assert_rule("HPACK-UPDATE-MISSING") { decode(lowered(40), "be") }
    assert_rule("HPACK-UPDATE-MISSING") { decode(lowered(0), "4001650166") }
    assert_decoded(lowered(0), "", [], [["c", "d"], ["a", "b"]], 68)

    decoder = lowered(40)
    assert_decoded(decoder, "3f09 be", [["c", "d"]], [["c", "d"]], 34)
    assert_decoded(decoder, "be", [["c", "d"]], [["c", "d"]], 34)
  end

  def test_a_lowered_limit_at_or_above_the_table_size_needs_no_size_update
    decoder = lowered(68)
    assert_decoded(decoder, "bf", [["a", "b"]], [["c", "d"], ["a", "b"]], 68)
    assert_equal 68, decoder.table.capacity
    assert_decoded(decoder, "4001650166", [["e", "f"]], [["e", "f"], ["c", "d"]], 68)
  end

  def test_a_lowered_limit_with_a_size_update
    assert_rule("HPACK-UPDATE-LIMIT") { decode(lowered(60), "3f61 82") }

    decoder = lowered(100)
    assert_decoded(decoder, "3f45 82", [[":method", "GET"]], [["c", "d"], ["a", "b"]], 68)
    assert_equal 100, decoder.table.capacity
  end

  def test_a_raised_limit
    decoder = Decoder.new
    decoder.max_table_size = 8192

    assert_decoded(decoder, "82", [[":method", "GET"]], [], 0)
    assert_decoded(decoder, "3fe13f", [], [], 0)
    assert_equal 8192, decoder.table.capacity
  end

  # RFC 9113 6.5.2: name + value + 32 per field
  def test_header_list_size
    wire = "828684410f7777772e6578616d706c652e636f6d"

    assert_equal REQUEST_1, pairs(decode(Decoder.new(max_header_list_size: 180), wire))

    decoder = Decoder.new(max_header_list_size: 179)
    block = Tana::HTTP2::HPACK::Block.new
    assert_rule("HPACK-LIST-SIZE") { decoder.decode(hex(wire), 0, 20, block) }
    assert_equal REQUEST_1.take(3), pairs(block)
    assert_equal REQUEST_TABLE_1, entries(decoder.table)
    assert_equal [[":method", "GET"], [":authority", "www.example.com"]], pairs(decode(decoder, "82be"))
  end

  def test_fields_past_the_list_size_are_not_copied
    decoder = Decoder.new(max_header_list_size: 5000)
    decode(decoder, hex("4003782d617f8707") + ("v" * 1030))
    block = Tana::HTTP2::HPACK::Block.new
    wire = hex("be" * 2000)

    assert_rule("HPACK-LIST-SIZE") { decoder.decode(wire, 0, wire.bytesize, block) }
    assert_equal 4, block.count
    assert_operator block.bytes.bytesize, :<, 5000
  end
end
