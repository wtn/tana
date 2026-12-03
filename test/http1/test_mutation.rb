require "test_helper"
require "tana/fields"
require "tana/http1/chunked"
require "tana/http1/request"
require "tana/http2/request_fields"

# Seeded byte mutations and random splits of HTTP/1.x request heads and
# chunked streams. Every input must either produce a valid parsed result
# or raise Tana::Error without hanging or crashing.
class TestHTTP1Mutation < Minitest::Test
  ROUNDS = 4000

  REQUEST_CORPUS = [
    "GET /items?a=1&b=2 HTTP/1.1\r\nHost: example.test:8080\r\nUser-Agent: curl/8.7.1\r\nAccept: */*\r\n\r\n".b,
    "POST /submit HTTP/1.1\r\nHost: example.test\r\nContent-Type: text/plain\r\nContent-Length: 11\r\nExpect: 100-continue\r\n\r\n".b,
    "POST /upload HTTP/1.1\r\nHost: example.test\r\nTransfer-Encoding: chunked\r\nTE: trailers\r\nTE: gzip\r\nX-Custom: val\r\n\r\n".b,
    "GET /cable HTTP/1.1\r\nHost: example.test\r\nUpgrade: websocket\r\nConnection: keep-alive, Upgrade\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n\r\n".b,
    "OPTIONS * HTTP/1.1\r\nHost: example.test\r\nConnection: close\r\n\r\n".b,
    "GET /legacy HTTP/1.0\r\nHost: example.test\r\nConnection: keep-alive\r\n\r\n".b,
  ].freeze

  CHUNKED_CORPUS = [
    "5\r\nhello\r\n6\r\n world\r\n0\r\n\r\n".b,
    "4\r\nWiki\r\n5\r\npedia\r\n0\r\nX-Checksum: deadbeef\r\nX-Note: ok\r\n\r\n".b,
    "000a\r\n0123456789\r\n0000\r\n\r\n".b,
    "0\r\n\r\n".b,
  ].freeze

  def mutate(random, wire)
    wire = wire.dup
    (1 + random.rand(3)).times do
      position = random.rand(wire.bytesize + 1)
      case random.rand(4)
      when 0 then wire.setbyte(position, random.rand(256)) if position < wire.bytesize
      when 1 then wire.bytesplice(position, random.rand(4), "")
      when 2 then wire.bytesplice(position, 0, random.bytes(1 + random.rand(3)))
      else wire.bytesplice(position, wire.bytesize - position, "")
      end
    end
    wire
  end

  def test_mutated_http1_requests
    random = Random.new(20_261_216)
    parser = Tana::HTTP1::Request.new
    errors = Hash.new(0)
    accepted = 0

    ROUNDS.times do
      wire = mutate(random, REQUEST_CORPUS[random.rand(REQUEST_CORPUS.length)])
      begin
        size = Tana::HTTP1::Request.size(wire, 4096)
        next if size == 0

        assert_operator size, :<=, wire.bytesize
        assert_operator size, :<=, 4096
        parser.parse(wire, size, "http", 4096)
        fields = Tana::Fields.new(parser.block)
        Tana::HTTP2::RequestFields.check(fields)
        assert_operator parser.block.count, :<=, Tana::HTTP1::Request::MAX_FIELDS + 5
        accepted += 1
      rescue Tana::Error => e
        errors[e.rule] += 1
      end
    end

    assert_operator accepted, :>, 50
    assert_operator errors.length, :>=, 8, errors.inspect
  end

  def test_mutated_chunked_streams
    random = Random.new(20_261_217)
    errors = Hash.new(0)
    completed = 0

    ROUNDS.times do
      wire = mutate(random, CHUNKED_CORPUS[random.rand(CHUNKED_CORPUS.length)])
      decoder = Tana::HTTP1::Chunked.new(256)
      pos = 0
      begin
        while pos < wire.bytesize && !decoder.done?
          step = 1 + random.rand(5)
          slice = wire.byteslice(pos, step)
          consumed = decoder.feed(slice)
          assert_operator consumed, :>=, 0
          assert_operator consumed, :<=, slice.bytesize
          pos += consumed
          decoder.take_data
          break if consumed == 0
        end
        if decoder.done?
          assert_operator decoder.total_bytes, :<=, 256
          completed += 1
        end
      rescue Tana::Error => e
        errors[e.rule] += 1
      end
    end

    assert_operator completed, :>, 50
    assert_operator errors.length, :>=, 4, errors.inspect
  end

  def test_random_splits_on_valid_chunked_stream
    random = Random.new(20_261_218)
    wire = "4\r\nWiki\r\n5\r\npedia\r\nE\r\n in\r\n\r\nchunks.\r\n0\r\nX-One: 1\r\nX-Two: two\r\n\r\nNEXT".b
    expected_consumed = wire.bytesize - 4

    200.times do
      decoder = Tana::HTTP1::Chunked.new(1024)
      out = String.new(encoding: Encoding::BINARY)
      pos = 0
      while pos < wire.bytesize && !decoder.done?
        step = 1 + random.rand(7)
        slice = wire.byteslice(pos, step)
        consumed = decoder.feed(slice)
        pos += consumed
        chunk = decoder.take_data
        out.append_as_bytes(chunk) unless chunk.empty?
      end

      assert_predicate decoder, :done?
      assert_equal expected_consumed, pos
      assert_equal "Wikipedia in\r\n\r\nchunks.", out
      assert_equal ["1", "two"], [decoder.trailers["x-one"], decoder.trailers["x-two"]]
    end
  end
end
