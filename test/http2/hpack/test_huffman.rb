require "support/hpack_helper"

class TestHuffman < Minitest::Test
  include HPACKTest

  Huffman = Tana::HTTP2::HPACK::Huffman

  def encoded(plain)
    out = binary("")
    Huffman.encode(plain, out)
    out
  end

  def decoded(bytes)
    out = binary("")
    Huffman.decode(bytes, 0, bytes.bytesize, out)
    out
  end

  # RFC 7541 Appendix B
  def test_codes
    assert_equal [0x0, 5], [Huffman::CODES[48], Huffman::LENGTHS[48]]
    assert_equal [0x3, 5], [Huffman::CODES[97], Huffman::LENGTHS[97]]
    assert_equal [0x1ff8, 13], [Huffman::CODES[0], Huffman::LENGTHS[0]]
    assert_equal [0x3ffffee, 26], [Huffman::CODES[255], Huffman::LENGTHS[255]]
    assert_equal [0x3fffffff, 30], [Huffman::CODES[256], Huffman::LENGTHS[256]]
  end

  # RFC 7541 C.4 and C.6
  def test_rfc_examples
    [
      ["www.example.com", "f1e3c2e5f23a6ba0ab90f4ff"],
      ["no-cache", "a8eb10649cbf"],
      ["Mon, 21 Oct 2013 20:13:21 GMT", "d07abe941054d444a8200595040b8166e082a62d1bff"],
      ["https://www.example.com", "9d29ad171863c78f0b97c8e9ae82ae43d3"],
    ].each do |plain, wire|
      assert_equal wire, unhex(encoded(plain))
      assert_equal wire.length / 2, Huffman.encoded_size(plain)
      assert_equal plain, decoded(hex(wire))
    end
  end

  def test_decode_appends_to_out_from_an_offset
    out = binary("ab")
    Huffman.decode(hex("00 a8eb10649cbf 00"), 1, 6, out)

    assert_equal "abno-cache", out
    assert_equal Encoding::BINARY, out.encoding
  end

  def test_empty
    assert_equal "", decoded(binary(""))
    assert_equal "", encoded("")
  end

  def test_padding_errors
    assert_rule("HPACK-HUFFMAN-PADDING") { decoded(hex("f1e3c2e5f23a6ba0ab90f4")) }
    assert_rule("HPACK-HUFFMAN-PADDING") { decoded(hex("f1e3c2e5f23a6ba0ab90f4fe")) }
    assert_rule("HPACK-HUFFMAN-PADDING") { decoded(hex("e7cf9bebe89b6fb16fa9b6ffff")) }
    assert_rule("HPACK-HUFFMAN-PADDING") { decoded(hex("ff")) }
  end

  def test_eos_symbol
    assert_rule("HPACK-HUFFMAN-EOS") { decoded(hex("1c7fffffffff")) }
  end

  def test_round_trip_of_single_bytes_and_byte_pairs
    256.times do |first|
      plain = first.chr.b

      assert_equal plain, decoded(encoded(plain))
    end
    256.times do |first|
      plain = binary("")
      256.times { |second| plain << first << second }

      assert_equal plain, decoded(encoded(plain))
    end
  end

  def test_round_trip_of_utf8
    text = "UTF-8でエンコードした日本語文字列"

    assert_equal text.b, decoded(encoded(text))
  end
end
