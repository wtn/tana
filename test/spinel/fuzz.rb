# Driver for the Spinel build of the parsers on mutated inputs: the
# request head, the chunked decoder, HPACK, the frame checks and
# multipart. Each target prints a count per outcome and a checksum of
# what it parsed, and the output under Spinel is compared with the
# output under CRuby (rake spinel).

require "tana/fields"
require "tana/http1/chunked"
require "tana/http1/request"
require "tana/http2/frame"
require "tana/http2/hpack/block"
require "tana/http2/hpack/decoder"
require "tana/http2/request_fields"
require "tana/multipart"

ROUNDS = 20_000

# A linear congruential generator, equal on both runtimes.
class Dice
  #: (Integer) -> void
  def initialize(seed)
    @state = seed
  end

  #: (Integer) -> Integer
  def roll(limit)
    @state = ((@state * 1_103_515_245) + 12_345) & 0x7fffffff
    (@state >> 8) % limit
  end
end

#: (Integer, String) -> Integer
def mix(sum, text)
  i = 0
  while i < text.bytesize
    sum = ((sum * 31) + text.getbyte(i)) & 0xffffffff
    i += 1
  end
  ((sum * 31) + 255) & 0xffffffff
end

# One to three edits: a byte, a cut, a token, or a truncation.
#: (Dice, String, Array[String]) -> String
def mutate(dice, seed, tokens)
  out = String.new(encoding: Encoding::BINARY)
  out << seed
  edits = 1 + dice.roll(3)
  while edits > 0
    edits -= 1
    position = dice.roll(out.bytesize + 1)
    kind = dice.roll(8)
    if kind < 3
      out.setbyte(position, dice.roll(256)) if position < out.bytesize
    elsif kind < 5
      length = dice.roll(4)
      length = out.bytesize - position if length > out.bytesize - position
      out.bytesplice(position, length, "")
    elsif kind < 7
      out.bytesplice(position, 0, tokens[dice.roll(tokens.length)])
    elsif dice.roll(4) == 0
      out.bytesplice(position, out.bytesize - position, "")
    end
  end
  out
end

#: (Hash[String, Integer], String) -> void
def count(tally, key)
  tally[key] = (tally[key] || 0) + 1
end

#: (String, Hash[String, Integer], Integer) -> void
def report(name, tally, sum)
  puts "#{name} checksum #{sum}"
  tally.keys.sort.each { |key| puts "  #{key} #{tally[key]}" }
end

HEAD_SEEDS = [
  "GET /items?a=1&b=2 HTTP/1.1\r\nHost: example.test:8080\r\nUser-Agent: curl/8.7.1\r\nAccept: */*\r\n\r\n",
  "POST /submit HTTP/1.1\r\nHost: example.test\r\nContent-Type: text/plain\r\nContent-Length: 11\r\nExpect: 100-continue\r\n\r\n",
  "POST /upload HTTP/1.1\r\nHost: example.test\r\nTransfer-Encoding: chunked\r\nTE: trailers\r\nX-Custom: val\r\n\r\n",
  "GET /cable HTTP/1.1\r\nHost: example.test\r\nUpgrade: websocket\r\nConnection: keep-alive, Upgrade\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n\r\n",
  "GET /legacy HTTP/1.0\r\nHost: example.test\r\nConnection: keep-alive\r\n\r\n",
]
HEAD_TOKENS = ["\r\n", "\n", ": ", " ", "\t", "Host", "Content-Length: 5\r\n", "Transfer-Encoding: chunked\r\n", "close", "HTTP/1.1", ",", "0", "%00", "*"]

def heads
  dice = Dice.new(20_261_220)
  tally = {}
  sum = 0
  parser = Tana::HTTP1::Request.new
  round = 0
  while round < ROUNDS
    round += 1
    wire = mutate(dice, HEAD_SEEDS[dice.roll(HEAD_SEEDS.length)], HEAD_TOKENS)
    begin
      size = Tana::HTTP1::Request.size(wire, 2048)
      if size == 0
        count(tally, "incomplete")
        next
      end
      parser.parse(wire, size, "http", 2048)
      block = parser.block
      Tana::HTTP2::RequestFields.check(Tana::Fields.new(block))
      i = 0
      while i < block.count
        sum = mix(sum, block.name(i))
        sum = mix(sum, block.value(i))
        i += 1
      end
      sum = mix(sum, "#{parser.version} #{parser.content_length} #{parser.chunked?} #{parser.keep_alive?} #{parser.websocket?}")
      count(tally, "ok")
    rescue Tana::Error => e
      count(tally, e.rule)
    end
  end
  report("head", tally, sum)
end

CHUNKED_SEEDS = [
  "5\r\nhello\r\n6\r\n world\r\n0\r\n\r\n",
  "4\r\nWiki\r\n5\r\npedia\r\n0\r\nX-Checksum: deadbeef\r\nX-Note: ok\r\n\r\n",
  "000a\r\n0123456789\r\n0000\r\n\r\n",
  "0\r\n\r\n",
]
CHUNKED_TOKENS = ["\r\n", "\n", ";", "0", "f", "F", " ", ": ", "0\r\n\r\n", "-"]

def chunks
  dice = Dice.new(20_261_221)
  tally = {}
  sum = 0
  round = 0
  while round < ROUNDS
    round += 1
    wire = mutate(dice, CHUNKED_SEEDS[dice.roll(CHUNKED_SEEDS.length)], CHUNKED_TOKENS)
    decoder = Tana::HTTP1::Chunked.new(256)
    buffer = String.new(encoding: Encoding::BINARY)
    position = 0
    begin
      while position < wire.bytesize && !decoder.done?
        step = 1 + dice.roll(7)
        buffer << wire.byteslice(position, step)
        position += step
        consumed = decoder.feed(buffer)
        buffer.bytesplice(0, consumed, "")
        sum = mix(sum, decoder.take_data)
      end
      if decoder.done?
        trailers = decoder.trailers
        sum = mix(sum, trailers.count.to_s) if trailers
        count(tally, "done")
      else
        count(tally, "incomplete")
      end
    rescue Tana::Error => e
      count(tally, e.rule)
    end
  end
  report("chunked", tally, sum)
end

HPACK_SEEDS = [
  "\x82\x87\x85\x41\x8c\xf1\xe3\xc2\xe5\xf2\x3a\x6b\xa0\xab\x90\xf4\xff\x40\x88\x25\xa8\x49\xe9\x5b\xa9\x7d\x7f\x89\x25\xa8\x49\xe9\x5b\xb8\xe8\xb4\xbf".b,
  "\x82\x86\x84\x41\x0fwww.example.com\x40\x0acustom-key\x0ccustom-value\xbe\x7e\x00\x0f\x2f\x00".b,
  "\x3f\xe1\x1f\x20\x82\x84\x86\x41\x8c\xf1\xe3\xc2\xe5\xf2\x3a\x6b\xa0\xab\x90\xf4\xff".b,
]
HPACK_TOKENS = ["\x80".b, "\xbe".b, "\xff".b, "\x7f".b, "\x3f\xe1\x1f".b, "\x20".b, "\x40".b, "\x00".b, "\x10".b, "\x82".b, "\x7e\x00".b]

def hpack
  dice = Dice.new(20_261_222)
  tally = {}
  sum = 0
  round = 0
  while round < ROUNDS
    round += 1
    wire = mutate(dice, HPACK_SEEDS[dice.roll(HPACK_SEEDS.length)], HPACK_TOKENS)
    decoder = Tana::HTTP2::HPACK::Decoder.new(max_table_size: 256, max_header_list_size: 2048)
    cut = dice.roll(wire.bytesize + 1)
    begin
      block = Tana::HTTP2::HPACK::Block.new
      decoder.decode(wire, 0, cut, block)
      decoder.decode(wire, cut, wire.bytesize - cut, block)
      i = 0
      while i < block.count
        sum = mix(sum, block.name(i))
        sum = mix(sum, block.value(i))
        i += 1
      end
      sum = mix(sum, decoder.table.size.to_s)
      count(tally, "ok")
    rescue Tana::Error => e
      count(tally, e.rule)
    end
  end
  report("hpack", tally, sum)
end

#: (Integer, Integer, Integer, String) -> String
def frame_bytes(type, flags, stream_id, payload)
  out = String.new(encoding: Encoding::BINARY)
  Tana::HTTP2::Frame.write_header(out, payload.bytesize, type, flags, stream_id)
  out << payload
  out
end

FRAME_SEED = frame_bytes(4, 0, 0, "\x00\x03\x00\x00\x00\x64\x00\x04\x00\x00\xff\xff".b) + frame_bytes(4, 1, 0, "") +
             frame_bytes(1, 0x25, 1, "\x00\x00\x00\x00\x0f\x82\x84".b) + frame_bytes(0, 9, 1, "\x03body\x00\x00\x00".b) +
             frame_bytes(8, 0, 0, "\x00\x00\x03\xe8".b) + frame_bytes(6, 0, 0, "12345678") +
             frame_bytes(2, 0, 3, "\x00\x00\x00\x01\x10".b) + frame_bytes(3, 0, 1, "\x00\x00\x00\x08".b) +
             frame_bytes(7, 0, 0, "\x00\x00\x00\x01\x00\x00\x00\x00bye".b) + frame_bytes(9, 4, 1, "\x82".b)
FRAME_TOKENS = ["\x00".b, "\x01".b, "\x08".b, "\x20".b, "\xff".b, "\x00\x00\x00".b]

def frames
  frame = Tana::HTTP2::Frame
  dice = Dice.new(20_261_223)
  tally = {}
  sum = 0
  round = 0
  while round < ROUNDS
    round += 1
    wire = mutate(dice, FRAME_SEED, FRAME_TOKENS)
    position = 0
    begin
      while true
        size = frame.size(wire, position, frame::MIN_FRAME_SIZE)
        break if size == 0

        frame.check(wire, position)
        type = frame.type(wire, position)
        if type == frame::DATA || type == frame::HEADERS
          sum = mix(sum, "#{frame.content_offset(wire, position) - position} #{frame.content_length(wire, position)}")
        end
        sum = mix(sum, "#{type} #{frame.flags(wire, position)} #{frame.stream_id(wire, position)} #{frame.dependency(wire, position)}")
        position += size
      end
      count(tally, "end")
    rescue Tana::Error => e
      count(tally, e.rule)
    end
  end
  report("frame", tally, sum)
end

class SumSink < Tana::Multipart::Sink
  attr_reader :sum #: Integer

  def initialize
    @sum = 0
  end

  def part(name, filename, content_type)
    @sum = mix(@sum, name)
    @sum = mix(@sum, filename.nil? ? "-" : filename)
    @sum = mix(@sum, content_type.nil? ? "-" : content_type)
  end

  def data(bytes)
    @sum = mix(@sum, bytes)
  end

  def part_end
    @sum = mix(@sum, "end")
  end
end

MULTIPART_SEEDS = [
  "--b\r\nContent-Disposition: form-data; name=\"title\"\r\n\r\ncafe\r\n--b\r\nContent-Disposition: form-data; name=\"upload\"; filename=\"a%22b.bin\"\r\nContent-Type: application/octet-stream\r\n\r\nline 1\r\n--not\r\n\r\n--b\r\n--b--\r\n",
  "preamble\r\n--b  \r\ncontent-disposition: form-data; name=a\r\nContent-Transfer-Encoding: binary\r\n\r\n1\r\n--b--epilogue",
  "--b--\r\n",
]
MULTIPART_TOKENS = ["\r\n", "--b", "\r\n--b", "--b--", "; filename=\"f\"", "\"", ";", "=", "\r", "\n", "\r\n\r\n", " ", ":", "name="]

def parts
  dice = Dice.new(20_261_224)
  tally = {}
  sum = 0
  round = 0
  while round < ROUNDS
    round += 1
    wire = mutate(dice, MULTIPART_SEEDS[dice.roll(MULTIPART_SEEDS.length)], MULTIPART_TOKENS)
    sink = SumSink.new
    begin
      parser = Tana::Multipart.new("b", sink)
      position = 0
      while position < wire.bytesize
        step = 1 + dice.roll(9)
        parser.feed(wire.byteslice(position, step))
        position += step
      end
      parser.finish
      count(tally, "closed #{parser.parts}")
    rescue Tana::Error => e
      count(tally, e.rule)
    end
    sum = mix(sum, sink.sum.to_s)
  end
  report("multipart", tally, sum)
end

heads
chunks
hpack
frames
parts
