require "support/fuzz"
require "tana/fields"
require "tana/http1/chunked"
require "tana/http1/request"
require "tana/http2/connection"
require "tana/http2/request_fields"
require "tana/multipart"
require "tana/multipart/form"
require "tana/multipart/sink"

module Fuzz
  # Each target is [seeds, tokens, callable].
  module Targets
    Frame = Tana::HTTP2::Frame
    HPACK = Tana::HTTP2::HPACK
    Connection = Tana::HTTP2::Connection

    HTTP1_SEEDS = [
      "GET /items?a=1&b=2 HTTP/1.1\r\nHost: example.test:8080\r\nUser-Agent: curl/8.7.1\r\nAccept: */*\r\n\r\n",
      "POST /submit HTTP/1.1\r\nHost: example.test\r\nContent-Type: text/plain\r\nContent-Length: 11\r\nExpect: 100-continue\r\n\r\n",
      "POST /upload HTTP/1.1\r\nHost: example.test\r\nTransfer-Encoding: chunked\r\nTE: trailers\r\nX-Custom: val\r\n\r\n",
      "GET /cable HTTP/1.1\r\nHost: example.test\r\nUpgrade: websocket\r\nConnection: keep-alive, Upgrade\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n\r\n",
      "OPTIONS * HTTP/1.1\r\nHost: example.test\r\nConnection: close\r\n\r\n",
      "GET /legacy HTTP/1.0\r\nHost: example.test\r\nConnection: keep-alive\r\n\r\n",
      "CONNECT example.test:443 HTTP/1.1\r\nHost: example.test:443\r\n\r\n",
      "GET http://example.test/absolute HTTP/1.1\r\nHost: example.test\r\nCookie: a=1\r\nCookie: b=2\r\n\r\n",
    ].freeze
    HTTP1_TOKENS = [
      "\r\n", "\n", "\r", ": ", " ", "\t", "\0", "Host", "Content-Length", "Transfer-Encoding", "chunked", "Connection",
      "Upgrade", "close", "keep-alive", "HTTP/1.1", "HTTP/1.0", "Expect", "100-continue", ",", ";", "identity", "0", "+1",
      "-1", "18446744073709551616", "\xa0", "\xff", "TE", "trailers", "Content-Length: 5\r\n",
      "Transfer-Encoding: chunked\r\n", "%00", "://", "*", "?", "#",
    ].map(&:b).freeze

    def self.http1_result(parser)
      block = parser.block
      [
        Array.new(block.count) { |i| [block.name(i), block.value(i)] },
        parser.version, parser.content_length, parser.chunked?, parser.keep_alive?, parser.expect_continue?,
        parser.websocket?, parser.websocket_key,
      ]
    end

    HTTP1_REUSED = Tana::HTTP1::Request.new

    # The head parser. A parser that was used before gives the result of
    # a new parser, and an accepted head has one framing.
    def self.http1(input)
      size = Tana::HTTP1::Request.size(input, 2048)
      return if size == 0

      Fuzz.check(size >= 4 && size <= input.bytesize && size <= 2048, "head size #{size} outside the buffer")
      fresh = Tana::HTTP1::Request.new
      error = nil
      begin
        fresh.parse(input, size, "http", 2048)
      rescue Tana::Error => e
        error = e
      end
      begin
        HTTP1_REUSED.parse(input, size, "http", 2048)
        Fuzz.check(error.nil?, "a used parser accepts a head that a new parser refuses with #{error&.rule}")
      rescue Tana::Error => e
        Fuzz.check(error && error.rule == e.rule, "a used parser refuses with #{e.rule}, a new parser with #{error&.rule.inspect}")
      end
      raise error if error

      result = http1_result(fresh)
      Fuzz.check(result == http1_result(HTTP1_REUSED), "a used parser gives another result")
      Fuzz.check(fresh.chunked? ? fresh.content_length == -1 : fresh.content_length >= 0, "chunked with a content length")
      result[0].each do |name, value|
        next if name.start_with?(":")

        Fuzz.check(!name.empty? && name.each_byte.none? { |byte| byte <= 0x20 || byte == 0x3a || byte >= 0x7f }, "field name #{name.inspect}")
        Fuzz.check(value.each_byte.none? { |byte| byte == 0 || byte == 0x0a || byte == 0x0d }, "field value #{value.inspect}")
      end
      Tana::HTTP2::RequestFields.check(Tana::Fields.new(fresh.block))
      Tana::HTTP1::Request.new(true).parse(input, size, "http", 2048)
    end

    CHUNKED_SEEDS = [
      "5\r\nhello\r\n6\r\n world\r\n0\r\n\r\n",
      "4\r\nWiki\r\n5\r\npedia\r\n0\r\nX-Checksum: deadbeef\r\nX-Note: ok\r\n\r\n",
      "000a\r\n0123456789\r\n0000\r\n\r\n",
      "3;name=value\r\nabc\r\n1;q=\"x\"\r\nd\r\n0\r\n\r\nNEXT",
      "0\r\n\r\n",
    ].freeze
    CHUNKED_TOKENS = ["\r\n", "\n", "\r", ";", "=", "\"", "0", "f", "F", "ffffffffffffffff", " ", "\t", ": ", "0\r\n\r\n", "\0", "0x", "-", "+"].map(&:b).freeze

    # [rule or nil, done, data, consumed, trailers] of a decode in pieces.
    def self.chunked_result(pieces)
      decoder = Tana::HTTP1::Chunked.new(512)
      data = "".b
      buffer = "".b
      consumed = 0
      rule = nil
      begin
        pieces.each do |piece|
          break if decoder.done?

          buffer << piece
          count = decoder.feed(buffer)
          Fuzz.check(count >= 0 && count <= buffer.bytesize, "consumed #{count} of #{buffer.bytesize}")
          buffer.bytesplice(0, count, "")
          consumed += count
          data << decoder.take_data
        end
      rescue Tana::Error => e
        rule = e.rule
      end
      Fuzz.check(decoder.total_bytes <= 512, "total #{decoder.total_bytes} above the limit") if rule.nil?
      trailers = decoder.done? && decoder.trailers ? Array.new(decoder.trailers.count) { |i| [decoder.trailers.name(i), decoder.trailers.value(i)] } : nil
      rule ? [rule] : [nil, decoder.done?, data, decoder.done? ? consumed : -1, trailers]
    end

    # The chunked decoder gives one result for each split of the input.
    def self.chunked(input)
      whole = chunked_result([input])
      split = chunked_result(Fuzz.pieces(input))
      Fuzz.check(whole == split, "whole #{whole.inspect} and split #{split.inspect}")
      bytes = chunked_result(input.each_char.to_a)
      Fuzz.check(whole == bytes, "whole #{whole.inspect} and bytes #{bytes.inspect}")
    end

    def self.hpack_block(pairs, **options)
      encoder = HPACK::Encoder.new(**options)
      out = "".b
      encoder.start(out)
      pairs.each { |name, value| encoder.field(out, name, value) }
      out
    end

    HPACK_PAIRS = [
      [":method", "GET"], [":scheme", "https"], [":path", "/index.html?q=1"], [":authority", "www.example.com"],
      ["custom-key", "custom-value"], ["cookie", "a=1"], ["cookie", "b=2"], ["accept-encoding", "gzip, deflate, br"],
    ].freeze
    HPACK_SEEDS = [
      hpack_block(HPACK_PAIRS),
      hpack_block(HPACK_PAIRS, huffman: false),
      hpack_block(HPACK_PAIRS + HPACK_PAIRS),
      "\x3f\xe1\x1f\x20\x82\x84\x86\x41\x8c\xf1\xe3\xc2\xe5\xf2\x3a\x6b\xa0\xab\x90\xf4\xff".b,
      "\x40\x0acustom-key\x0dcustom-header\xbe\xbe\x7e\x00\x0f\x2f\x00".b,
    ].freeze
    HPACK_TOKENS = ["\x80", "\xbe", "\xff", "\x7f", "\x3f\xe1\x1f", "\x20", "\x3f\xe1\xff\xff\xff\x0f", "\x40", "\x00", "\x10", "\xff\xff\xff\xff\x0f", "\x82", "\x7e\x00"].map(&:b).freeze

    # The decoder over up to three header blocks on one table. A block
    # inside a buffer decodes as the block alone, and a decoded list
    # survives the encoder and a second decoder.
    def self.hpack(input)
      decoder = HPACK::Decoder.new(max_table_size: 256, max_header_list_size: 2048)
      alone = HPACK::Decoder.new(max_table_size: 256, max_header_list_size: 2048)
      random = Fuzz.random_for(input)
      cuts = [0, random.rand(input.bytesize + 1), random.rand(input.bytesize + 1), input.bytesize].sort
      3.times do |index|
        block = HPACK::Block.new
        slice = HPACK::Block.new
        complete = true
        rule = nil
        begin
          alone.decode(input.byteslice(cuts[index], cuts[index + 1] - cuts[index]), 0, cuts[index + 1] - cuts[index], slice)
        rescue Tana::Error => e
          rule = e.rule
        end
        begin
          decoder.decode(input, cuts[index], cuts[index + 1] - cuts[index], block)
          Fuzz.check(rule.nil?, "the block alone is refused with #{rule}")
        rescue Tana::Error => e
          Fuzz.check(rule == e.rule, "#{e.rule} in the buffer and #{rule.inspect} alone")
          raise unless e.rule == "HPACK-LIST-SIZE"

          complete = false
        end
        Fuzz.check(block.bytes == slice.bytes && block.count == slice.count, "the block reads bytes outside its range")
        table = decoder.table
        Fuzz.check(table.size <= table.capacity && table.capacity <= 256, "table size #{table.size} capacity #{table.capacity}")
        table.length.times { |i| table.name(i + 1) + table.value(i + 1) }
        pairs = Array.new(block.count) { |i| [block.name(i), block.value(i)] }
        next unless complete

        Fuzz.check(pairs.sum { |name, value| name.bytesize + value.bytesize + 32 } <= 2048, "list above the limit")
        again = HPACK::Block.new
        wire = hpack_block(pairs)
        HPACK::Decoder.new(max_header_list_size: 4096).decode(wire, 0, wire.bytesize, again)
        Fuzz.check(pairs == Array.new(again.count) { |i| [again.name(i), again.value(i)] }, "the list changed in a round trip")
      end

      out = "".b
      HPACK::Huffman.encode(input, out)
      Fuzz.check(out.bytesize == HPACK::Huffman.encoded_size(input), "Huffman size")
      back = "".b
      HPACK::Huffman.decode(out, 0, out.bytesize, back)
      Fuzz.check(back == input, "Huffman round trip")
      HPACK::Huffman.decode(input, 0, input.bytesize, "".b)
    end

    def self.wire(type, flags, stream_id, payload)
      out = "".b
      Frame.write_header(out, payload.bytesize, type, flags, stream_id)
      out << payload
    end

    FRAME_SEEDS = [
      wire(Frame::SETTINGS, 0, 0, [3, 100, 4, 65_535].pack("nNnN")) + wire(Frame::SETTINGS, 1, 0, "") +
        wire(Frame::HEADERS, 0x25, 1, [0, 15].pack("NC") + hpack_block(HPACK_PAIRS)) +
        wire(Frame::DATA, 0x9, 1, "\x03body\0\0\0") + wire(Frame::WINDOW_UPDATE, 0, 0, [1000].pack("N")),
      wire(Frame::PING, 0, 0, "12345678") + wire(Frame::PRIORITY, 0, 3, [1, 16].pack("NC")) +
        wire(Frame::RST_STREAM, 0, 1, [8].pack("N")) + wire(Frame::GOAWAY, 0, 0, [1, 0].pack("NN") + "bye") +
        wire(Frame::CONTINUATION, 4, 1, "\x82") + wire(Frame::PUSH_PROMISE, 4, 1, [2].pack("N") + "\x82") + wire(0x10, 0, 0, "x"),
    ].freeze

    # The frame checks and the accessors over a buffer of frames.
    def self.frame(input)
      position = 0
      while (size = Frame.size(input, position, Frame::MIN_FRAME_SIZE)) > 0
        Fuzz.check(size == Frame::HEADER_SIZE + Frame.length(input, position), "frame size")
        begin
          Frame.check(input, position)
        rescue Tana::Error => e
          Fuzz.check(Frame.error_code(e.rule).between?(1, 6), "error code of #{e.rule}")
          Frame.stream_error?(e.rule, Frame.stream_id(input, position))
          raise
        end
        type = Frame.type(input, position)
        if type == Frame::DATA || type == Frame::HEADERS || type == Frame::PUSH_PROMISE
          offset = Frame.content_offset(input, position)
          length = Frame.content_length(input, position)
          Fuzz.check(offset >= position + Frame::HEADER_SIZE && length >= 0 && offset + length <= position + size, "content #{offset}+#{length} outside the frame")
        end
        Fuzz.check(Frame.dependency(input, position).between?(0, Frame::MAX_STREAM_ID), "dependency")
        if type == Frame::SETTINGS
          Frame.setting_count(input, position).times do |index|
            Frame.check_setting(Frame.setting_id(input, position, index), Frame.setting_value(input, position, index))
          end
        end
        position += size
      end
    end

    STREAM_IDS = [0, 1, 3, 5, 7, 9, 2, 11, 1, 3, 0x7fffffff, 0, 1, 5, 13, 15].freeze
    GET = [[":method", "GET"], [":scheme", "http"], [":authority", "example.com"], [":path", "/"]].freeze
    POST = [[":method", "POST"], [":scheme", "http"], [":authority", "example.com"], [":path", "/upload"], ["content-length", "8"]].freeze
    EMPTY_FIELDS = Tana::Fields.new(HPACK::Block.new)

    # Frames from records of [kind, flags, stream, length, payload]. The
    # kinds above CONTINUATION write whole requests and valid settings.
    def self.frames(input)
      encoder = HPACK::Encoder.new
      out = []
      position = 0
      next_id = 1
      while position + 4 <= input.bytesize
        kind = input.getbyte(position) & 0x0f
        flags = input.getbyte(position + 1)
        stream_id = STREAM_IDS[input.getbyte(position + 2) & 0x0f]
        length = input.getbyte(position + 3)
        payload = input.byteslice(position + 4, length)
        position += 4 + length
        case kind
        when 10, 11
          block = "".b
          encoder.start(block)
          (kind == 10 ? GET : POST).each { |name, value| encoder.field(block, name, value) }
          out << wire(Frame::HEADERS, (kind == 10 ? 5 : 4) & (flags | 4), next_id, block)
          out << wire(Frame::DATA, flags & 1, next_id, payload) if kind == 11
          next_id += 2
        when 12
          out << wire(Frame::SETTINGS, 0, 0, payload.byteslice(0, payload.bytesize / 6 * 6))
        when 13
          out << wire(Frame::WINDOW_UPDATE, 0, stream_id, [payload.sum + 1].pack("N"))
        when 14
          out << wire(Frame::RST_STREAM, 0, next_id - 2, [8].pack("N")) if next_id > 1
        when 15
          out << wire(input.getbyte(position - length - 4) >> 4, flags, stream_id, payload)
        else
          out << wire(kind, flags, stream_id, payload)
        end
      end
      out
    end

    # Feeds the pieces and answers each request. Returns what the peer
    # can observe, with the frames from the engine checked.
    def self.connection_result(pieces, increments)
      connection = Connection.new(max_concurrent_streams: 4, max_header_list_size: 1024, max_continuation_frames: 4)
      connection.start(1.0)
      output = "".b
      events = []
      body = "response".b
      pieces.each do |piece|
        closed = connection.closed?
        connection.receive(piece, 2.0)
        while (code = connection.next_event) != Connection::EVENT_NONE
          Fuzz.check(!closed, "an event after the close")
          id = connection.event_stream_id
          events << [code, id, connection.event_error_code, connection.event_rule] unless code == Connection::EVENT_WINDOW
          case code
          when Connection::EVENT_HEADERS
            connection.send_head(id, 200, EMPTY_FIELDS, false)
            connection.send_data(id, body, 0, body.bytesize, true)
          when Connection::EVENT_DATA
            stream = connection.event_source
            connection.consume(id, connection.take_body(stream).bytesize) if stream
          end
        end
        Fuzz.check(connection.stream_count <= 4, "#{connection.stream_count} streams")
        chunk = connection.take_output
        Fuzz.check(!closed || chunk.empty?, "output after the close")
        output << chunk
      end

      decoder = HPACK::Decoder.new
      head = "".b
      data = 0
      goaway = -1
      position = 0
      while (size = Frame.size(output, position, Frame::MAX_FRAME_SIZE)) > 0
        Frame.check(output, position)
        case Frame.type(output, position)
        when Frame::DATA
          data += Frame.length(output, position)
        when Frame::HEADERS, Frame::CONTINUATION
          if Frame.type(output, position) == Frame::HEADERS
            head << output.byteslice(Frame.content_offset(output, position), Frame.content_length(output, position))
          else
            head << output.byteslice(position + 9, size - 9)
          end
          if Frame.flags(output, position) & Frame::FLAG_END_HEADERS != 0
            decoder.decode(head, 0, head.bytesize, HPACK::Block.new)
            head = "".b
          end
        when Frame::GOAWAY
          goaway = Frame.uint32(output, position + 13)
        end
        position += size
      end
      Fuzz.check(position == output.bytesize, "a partial frame in the output")
      Fuzz.check(data <= Frame::DEFAULT_WINDOW_SIZE + increments, "#{data} DATA bytes above the window")
      Fuzz.check(connection.closed? == (goaway > 0) || goaway == 0, "closed #{connection.closed?} with GOAWAY #{goaway}")
      [events, connection.closed?, goaway]
    rescue Tana::Error => e
      raise Violation, "the engine output is not valid: #{e.rule}"
    end

    CONNECTION_SEEDS = [
      "\x0a\x05\x00\x00\x0b\x00\x00\x08response\x0d\x00\x00\x01\x10\x06\x00\x00\x0812345678".b,
      "\x0c\x00\x00\x0c\x00\x04\x00\x00\xff\xff\x00\x03\x00\x00\x00\x64\x01\x00\x01\x02\x82\x84\x09\x04\x01\x02\x86\x41\x0e\x00\x00\x00".b,
      "\x00\x01\x01\x04data\x03\x00\x01\x04\x00\x00\x00\x08\x02\x00\x03\x05\x00\x00\x00\x01\x10\x07\x00\x00\x08\x00\x00\x00\x00\x00\x00\x00\x00".b,
      "\x0a\x00\x00\x00\x09\x00\x01\x00\x09\x00\x01\x00\x09\x04\x01\x00\x08\x00\x01\x04\x00\x00\x00\x00\x04\x01\x00\x00".b,
    ].freeze
    CONNECTION_TOKENS = [
      "\x0a\x05\x00\x00", "\x0b\x00\x00\x04body", "\x0e\x00\x00\x00", "\x06\x00\x00\x0812345678", "\x04\x00\x00\x00",
      "\x09\x00\x01\x00", "\x00\x00\x01\x00", "\x0d\x00\x00\x01\x01", "\x01\x05\x01\x01\x82", "\x04\x01\x00\x00",
    ].map(&:b).freeze

    # The connection engine gives the peer one view when the bytes come
    # frame by frame and in small pieces, and writes valid frames inside
    # the send window. The answers of the app follow each frame in both.
    def self.connection(input)
      list = frames(input)
      increments = 0
      list.each { |frame| increments += Frame.uint31(frame, 9) if Frame.type(frame, 0) == Frame::WINDOW_UPDATE && frame.bytesize == 13 }
      list = [Frame::PREFACE, wire(Frame::SETTINGS, 0, 0, ""), wire(Frame::SETTINGS, 1, 0, ""), *list]
      whole = connection_result(list, increments)
      split = connection_result(Fuzz.pieces(list.join), increments)
      Fuzz.check(whole == split, "by frame #{whole.inspect} and split #{split.inspect}")
      connection_result([list.join], increments)
    end

    # Records the parts.
    class Parts < Tana::Multipart::Sink
      attr_reader :parts

      def initialize
        @parts = []
        @open = false
      end

      def part(name, filename, content_type)
        Fuzz.check(!@open, "a part inside a part")
        @open = true
        @parts << [name, filename, content_type, "".b]
      end

      def data(bytes)
        Fuzz.check(@open && !bytes.empty?, "data outside a part, or empty data")
        @parts.last[3] << bytes
      end

      def part_end
        Fuzz.check(@open, "part_end outside a part")
        @open = false
      end
    end

    MULTIPART_SEEDS = [
      "--b\r\nContent-Disposition: form-data; name=\"title\"\r\n\r\ncaf\xc3\xa9\r\n--b\r\nContent-Disposition: form-data; name=\"upload\"; filename=\"a%22b.bin\"\r\nContent-Type: application/octet-stream\r\n\r\nline 1\r\n--not\r\n\r\n--b\0\r\n--b\r\nContent-Disposition: form-data; name=\"empty\"; filename=\"\"\r\nContent-Type: application/octet-stream\r\n\r\n\r\n--b--\r\n",
      "preamble\r\n--b  \r\ncontent-disposition: form-data; name=a\r\nContent-Transfer-Encoding: binary\r\n\r\n1\r\n--b--epilogue",
      "--b--\r\n",
    ].freeze
    MULTIPART_TOKENS = [
      "\r\n", "--b", "\r\n--b", "--b--", "\r\n--b--\r\n", "Content-Disposition: form-data; name=\"a\"", "Content-Type: ", "; filename=\"f\"",
      "filename*=UTF-8''x", "\"", "\\", ";", "=", "\r", "\n", "\0", "\r\n\r\n", " ", "\t", ":", "name=",
    ].map(&:b).freeze

    def self.multipart_result(pieces)
      sink = Parts.new
      parser = Tana::Multipart.new("b", sink)
      rule = nil
      begin
        pieces.each { |piece| parser.feed(piece) }
        parser.finish
      rescue Tana::Error => e
        rule = e.rule
      end
      Fuzz.check(parser.parts >= sink.parts.length && parser.parts <= Tana::Multipart::MAX_PARTS, "part count")
      [rule, sink.parts]
    end

    # The multipart parser gives one result for each split of the body,
    # and the form sink takes the same body.
    def self.multipart(input)
      whole = multipart_result([input])
      split = multipart_result(Fuzz.pieces(input))
      Fuzz.check(whole == split, "whole #{whole.inspect} and split #{split.inspect}")
      bytes = multipart_result(input.each_char.to_a)
      Fuzz.check(whole == bytes, "whole #{whole.inspect} and bytes #{bytes.inspect}")

      form = Tana::Multipart::Form.new(Parts.new, 64, 256)
      parser = Tana::Multipart.new("b", form)
      Fuzz.pieces(input).each { |piece| parser.feed(piece) }
      parser.finish
      form.count.times { |i| form[form.name(i)] + form.value(i) }
    end

    ALL = {
      "http1" => [HTTP1_SEEDS, HTTP1_TOKENS, method(:http1)],
      "chunked" => [CHUNKED_SEEDS, CHUNKED_TOKENS, method(:chunked)],
      "hpack" => [HPACK_SEEDS, HPACK_TOKENS, method(:hpack)],
      "frame" => [FRAME_SEEDS, [], method(:frame)],
      "connection" => [CONNECTION_SEEDS, CONNECTION_TOKENS, method(:connection)],
      "multipart" => [MULTIPART_SEEDS, MULTIPART_TOKENS, method(:multipart)],
    }.freeze
  end
end
