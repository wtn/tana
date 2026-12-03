require "test_helper"
require "tana/http2/hpack/decoder"
require "tana/http2/hpack/encoder"

module HPACKTest
  include TanaTest

  REQUEST_1 = [[":method", "GET"], [":scheme", "http"], [":path", "/"], [":authority", "www.example.com"]].freeze
  REQUEST_2 = (REQUEST_1 + [["cache-control", "no-cache"]]).freeze
  REQUEST_3 = [
    [":method", "GET"], [":scheme", "https"], [":path", "/index.html"], [":authority", "www.example.com"],
    ["custom-key", "custom-value"],
  ].freeze
  REQUEST_TABLE_1 = [[":authority", "www.example.com"]].freeze
  REQUEST_TABLE_2 = [["cache-control", "no-cache"], [":authority", "www.example.com"]].freeze
  REQUEST_TABLE_3 = ([["custom-key", "custom-value"]] + REQUEST_TABLE_2).freeze

  DATE_1 = "Mon, 21 Oct 2013 20:13:21 GMT"
  DATE_2 = "Mon, 21 Oct 2013 20:13:22 GMT"
  LOCATION = "https://www.example.com"
  COOKIE = "foo=ASDJKHQKBZXOQWEOPIUAXQWEOIU; max-age=3600; version=1"
  RESPONSE_1 = [[":status", "302"], ["cache-control", "private"], ["date", DATE_1], ["location", LOCATION]].freeze
  RESPONSE_2 = [[":status", "307"], ["cache-control", "private"], ["date", DATE_1], ["location", LOCATION]].freeze
  RESPONSE_3 = [
    [":status", "200"], ["cache-control", "private"], ["date", DATE_2], ["location", LOCATION],
    ["content-encoding", "gzip"], ["set-cookie", COOKIE],
  ].freeze
  RESPONSE_TABLE_1 = [["location", LOCATION], ["date", DATE_1], ["cache-control", "private"], [":status", "302"]].freeze
  RESPONSE_TABLE_2 = [[":status", "307"], ["location", LOCATION], ["date", DATE_1], ["cache-control", "private"]].freeze
  RESPONSE_TABLE_3 = [["set-cookie", COOKIE], ["content-encoding", "gzip"], ["date", DATE_2]].freeze

  def pairs(block)
    Array.new(block.count) { |i| [block.name(i), block.value(i)] }
  end

  def decode(decoder, wire)
    input = wire.encoding == Encoding::BINARY ? wire : hex(wire)
    block = Tana::HTTP2::HPACK::Block.new
    decoder.decode(input, 0, input.bytesize, block)
    block
  end

  def entries(table)
    Array.new(table.length) { |i| [table.name(i + 1), table.value(i + 1)] }
  end

  def encode(encoder, fields)
    out = binary("")
    encoder.start(out)
    fields.each { |name, value| encoder.field(out, name, value) }
    out
  end

  def assert_decoded(decoder, wire, fields, table, table_size)
    assert_equal fields, pairs(decode(decoder, wire))
    assert_equal table, entries(decoder.table)
    assert_equal table_size, decoder.table.size
  end

  def assert_encoded(encoder, fields, wire, table, table_size)
    assert_equal wire, unhex(encode(encoder, fields))
    assert_equal table, entries(encoder.table)
    assert_equal table_size, encoder.table.size
  end
end
