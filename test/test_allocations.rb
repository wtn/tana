require "test_helper"
require "tana/fields"
require "tana/http1/request"
require "tana/http2/frame"
require "tana/http2/hpack/decoder"
require "tana/http2/hpack/encoder"
require "tana/http2/request_fields"

# The allocation budget of the wire codecs under CRuby. A count above
# the budget is a regression.
class TestAllocations < Minitest::Test
  include TanaTest

  ROUNDS = 200
  NAME = "x-request-id".freeze
  STATUS = ":status".freeze
  OK = "200".freeze
  TYPE = "content-type".freeze
  HTML = "text/html".freeze
  BODY = "hello".freeze
  GET = "GET".freeze

  # Fills the inline caches of allocations itself.
  def setup
    allocations { nil }
  end

  # The objects allocated by ROUNDS calls of the block, after a warm-up
  # that fills the inline caches and the dynamic table.
  def allocations
    ROUNDS.times { yield }
    GC.disable
    before = GC.stat(:total_allocated_objects)
    ROUNDS.times { yield }
    GC.stat(:total_allocated_objects) - before
  ensure
    GC.enable
  end

  # The request HAProxy sends for an HTTP/1.1 client: literals with
  # incremental indexing and no Huffman coding.
  def haproxy_block
    hex(
      "8287441f2f6170692f726f6f6d732f312f6d657373616765733f6265666f72653d3432660f3132372e302e302e313a34373338" \
      "317a0a6375726c2f382e372e3153106170706c69636174696f6e2f6a736f6e000c782d726571756573742d696406613162326333",
    )
  end

  # The same fields as curl sends them, with Huffman coding.
  def huffman_block
    out = binary("")
    encoder = Tana::HTTP2::HPACK::Encoder.new
    [[":method", "GET"], [":scheme", "http"], [":path", "/api/rooms/1/messages?before=42"], ["user-agent", "curl/8.7.1"]].each do |name, value|
      encoder.field(out, name, value)
    end
    out
  end

  def test_decoding_a_header_block
    [haproxy_block, huffman_block].each do |wire|
      decoder = Tana::HTTP2::HPACK::Decoder.new
      block = Tana::HTTP2::HPACK::Block.new
      count = allocations do
        block.clear
        decoder.decode(wire, 0, wire.bytesize, block)
      end

      assert_operator count, :<=, ROUNDS / 10
    end
  end

  def test_reading_a_field
    wire = haproxy_block
    block = Tana::HTTP2::HPACK::Block.new
    Tana::HTTP2::HPACK::Decoder.new.decode(wire, 0, wire.bytesize, block)
    fields = Tana::Fields.new(block)

    assert_equal ROUNDS, allocations { fields.get(Tana::HTTP2::FieldName::PATH) }
    assert_equal ROUNDS, allocations { fields[NAME] }
    assert_equal 0, allocations { fields.include?(NAME) }
    assert_equal 0, allocations { fields.value_equal?(Tana::HTTP2::FieldName::METHOD, GET) }
    assert_equal 0, allocations { fields.check }
  end

  def test_encoding_a_header_block
    encoder = Tana::HTTP2::HPACK::Encoder.new
    out = String.new(encoding: Encoding::BINARY, capacity: 256)
    count = allocations do
      out.clear
      encoder.start(out)
      encoder.field(out, STATUS, OK)
      encoder.field(out, TYPE, HTML)
    end

    assert_equal 0, count

    block = Tana::HTTP2::HPACK::Block.new
    block.add_strings(STATUS, OK)
    block.add_strings(TYPE, HTML)
    count_at = allocations do
      out.clear
      encoder.start(out)
      encoder.field_at(out, block, 0)
      encoder.field_at(out, block, 1)
    end

    assert_equal 0, count_at
  end

  def test_writing_and_reading_frames
    block = hex("8284")
    out = String.new(encoding: Encoding::BINARY, capacity: 256)
    count = allocations do
      out.clear
      Tana::HTTP2::Frame.write_headers(out, 1, block, false, 16_384)
      Tana::HTTP2::Frame.write_data(out, 1, BODY, 0, 5, true)
      Tana::HTTP2::Frame.write_window_update(out, 0, 5)
      position = 0
      while (size = Tana::HTTP2::Frame.size(out, position, 16_384)) > 0
        Tana::HTTP2::Frame.check(out, position)
        Tana::HTTP2::Frame.content_length(out, position)
        position += size
      end
    end

    assert_equal 0, count
  end

  def test_http1_parser_with_a_fresh_header_block
    raw = "GET /small HTTP/1.1\r\nHost: localhost\r\n\r\n".b.freeze
    parser = Tana::HTTP1::Request.new
    count = allocations { parser.parse(raw, raw.bytesize, "http".freeze) }

    # One block, its byte string and the entry array.
    assert_operator count, :<=, 3 * ROUNDS
  end

  def test_parsing_an_http1_request
    raw = "GET /api/rooms/1/messages?before=42 HTTP/1.1\r\nHost: 127.0.0.1:47381\r\nUser-Agent: curl/8.7.1\r\nAccept: application/json\r\nX-Request-Id: a1b2c3\r\n\r\n".b.freeze
    scheme = "http".freeze
    parser = Tana::HTTP1::Request.new
    block = Tana::HTTP2::HPACK::Block.new(256)
    fields = Tana::Fields.new(block)
    count = allocations do
      size = Tana::HTTP1::Request.size(raw)
      parser.parse(raw, size, scheme, Tana::HTTP1::Request::MAX_LENGTH, block)
      Tana::HTTP2::RequestFields.check(fields)
    end

    assert_operator count, :<=, ROUNDS / 10
  end

  def test_http1_fields_from_a_mutable_buffer
    raw = "GET / HTTP/1.1\r\nHost: localhost\r\nUser-Agent: curl\r\nX-Custom: value\r\n\r\n".b
    parser = Tana::HTTP1::Request.new
    count = allocations do
      parser.parse_fields(raw, raw.bytesize, "http".freeze, 16_384, "".freeze)
    end

    # Block, storage, entries and Fields.
    assert_operator count, :<=, 4 * ROUNDS
  end

  def test_server_http1_fields_survive_the_next_request
    raw = "GET /first HTTP/1.1\r\nHost: x\r\nX-Request-Id: one\r\n\r\n".b
    scheme = "http".freeze
    parser = Tana::HTTP1::Request.new
    fields = nil
    count = allocations do
      parser.parse(raw, Tana::HTTP1::Request.size(raw), scheme)
      fields = Tana::Fields.new(parser.block)
      Tana::HTTP2::RequestFields.check(fields)
    end
    assert_operator count, :<=, 6 * ROUNDS
    raw.replace("GET /next HTTP/1.1\r\nHost: x\r\nX-Request-Id: two\r\n\r\n")
    parser.parse(raw, raw.bytesize, scheme)
    assert_equal "/first", fields[":path"]
    assert_equal "one", fields["x-request-id"]
  end
end
