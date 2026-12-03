require "tana/error"
require "tana/fields"
require "tana/http2/hpack/block"
require "tana/http2/request_fields"

module Tana
  module HTTP1
    # Strict RFC 9112 section 7.1 incremental chunked transfer-coding
    # decoder with trailer validation and body size limit enforcement.
    class Chunked
      STATE_SIZE = 0
      STATE_DATA = 1
      STATE_DATA_CRLF = 2
      STATE_TRAILERS = 3
      STATE_DONE = 4

      MAX_HEX_DIGITS = 15
      MAX_TRAILER_BYTES = 16_384
      MAX_TRAILER_FIELDS = 32

      attr_reader :total_bytes #: Integer
      attr_reader :trailers #: Fields?

      #: (?Integer) -> void
      def initialize(max_body_size = 104_857_600)
        @max_body_size = max_body_size
        @state = STATE_SIZE
        @remaining = 0
        @total_bytes = 0
        @line = String.new(encoding: Encoding::BINARY)
        @data = String.new(encoding: Encoding::BINARY)
        @trailer_block = nil
        @trailers = nil
        @trailer_bytes = 0
        @trailer_count = 0
      end

      #: () -> bool
      def done?
        @state == STATE_DONE
      end

      # Feeds bytes from offset and returns the count of bytes consumed
      # up to the end of the chunked body (or end of input).
      #: (String, ?Integer) -> Integer
      def feed(bytes, offset = 0)
        length = bytes.bytesize
        pos = offset
        while pos < length && @state != STATE_DONE
          case @state
          when STATE_SIZE
            pos = read_size(bytes, pos, length)
          when STATE_DATA
            avail = length - pos
            take = avail < @remaining ? avail : @remaining
            if take > 0
              @data.bytesplice(@data.bytesize, 0, bytes, pos, take)
              pos += take
              @remaining -= take
            end
            @state = STATE_DATA_CRLF if @remaining == 0
          when STATE_DATA_CRLF
            pos = read_data_crlf(bytes, pos, length)
          when STATE_TRAILERS
            pos = read_trailers(bytes, pos, length)
          end
        end
        pos - offset
      end

      # Returns buffered decoded body bytes and clears the buffer.
      #: () -> String
      def take_data
        return HTTP2::HPACK::Block::EMPTY if @data.empty?

        out = @data
        @data = String.new(encoding: Encoding::BINARY)
        out
      end

      private

      #: (String, Integer, Integer) -> Integer
      def read_size(bytes, pos, length)
        # A whole size line, the common case.
        if @line.empty?
          size = 0
          at = pos
          while at < length && at - pos < MAX_HEX_DIGITS
            byte = bytes.getbyte(at)
            if byte >= 0x30 && byte <= 0x39
              size = (size * 16) + byte - 0x30
            elsif byte >= 0x61 && byte <= 0x66
              size = (size * 16) + byte - 0x57
            elsif byte >= 0x41 && byte <= 0x46
              size = (size * 16) + byte - 0x37
            else
              break
            end
            at += 1
          end
          if at > pos && at + 1 < length && bytes.getbyte(at) == 0x0d && bytes.getbyte(at + 1) == 0x0a
            start_chunk(size)
            return at + 2
          end
        end

        while pos < length
          byte = bytes.getbyte(pos)
          pos += 1
          if byte == 0x0a
            if @line.empty? || @line.getbyte(@line.bytesize - 1) != 0x0d
              raise Error.new("HTTP1-CHUNK-SIZE", "http1: chunk size line has bare LF")
            end

            size = parse_hex(@line, @line.bytesize - 1)
            @line.clear
            start_chunk(size)
            return pos
          end
          if @line.bytesize > 0 && @line.getbyte(@line.bytesize - 1) == 0x0d
            raise Error.new("HTTP1-CHUNK-SIZE", "http1: bare CR in chunk size line")
          end
          raise Error.new("HTTP1-CHUNK-SIZE", "http1: chunk size line too long") if @line.bytesize >= MAX_HEX_DIGITS + 2

          @line << byte
        end
        pos
      end

      #: (Integer) -> void
      def start_chunk(size)
        if size == 0
          @state = STATE_TRAILERS
          return
        end

        @total_bytes += size
        raise Error.new("LIMIT-BODY", "request body exceeds #{@max_body_size} bytes") if @total_bytes > @max_body_size

        @remaining = size
        @state = STATE_DATA
        nil
      end

      #: (String, Integer) -> Integer
      def parse_hex(line, length)
        if length == 0 || length > MAX_HEX_DIGITS
          raise Error.new("HTTP1-CHUNK-SIZE", "http1: invalid chunk size")
        end

        value = 0
        i = 0
        while i < length
          byte = line.getbyte(i)
          digit =
            if byte >= 0x30 && byte <= 0x39
              byte - 0x30
            elsif byte >= 0x41 && byte <= 0x46
              byte - 0x37
            elsif byte >= 0x61 && byte <= 0x66
              byte - 0x57
            else
              raise Error.new("HTTP1-CHUNK-SIZE", "http1: invalid byte in chunk size")
            end
          value = (value * 16) + digit
          i += 1
        end
        value
      end

      #: (String, Integer, Integer) -> Integer
      def read_data_crlf(bytes, pos, length)
        if @line.empty? && pos + 1 < length && bytes.getbyte(pos) == 0x0d && bytes.getbyte(pos + 1) == 0x0a
          @state = STATE_SIZE
          return pos + 2
        end

        while pos < length
          byte = bytes.getbyte(pos)
          pos += 1
          if @line.empty?
            raise Error.new("HTTP1-CHUNK-CRLF", "http1: expected CR after chunk data") unless byte == 0x0d

            @line << byte
          else
            raise Error.new("HTTP1-CHUNK-CRLF", "http1: expected LF after chunk data CR") unless byte == 0x0a

            @line.clear
            @state = STATE_SIZE
            return pos
          end
        end
        pos
      end

      #: (String, Integer, Integer) -> Integer
      def read_trailers(bytes, pos, length)
        while pos < length
          byte = bytes.getbyte(pos)
          pos += 1
          @trailer_bytes += 1
          raise Error.new("HTTP1-TRAILER-LENGTH", "http1: trailer section above #{MAX_TRAILER_BYTES} bytes") if @trailer_bytes > MAX_TRAILER_BYTES

          if byte == 0x0a
            if @line.empty? || @line.getbyte(@line.bytesize - 1) != 0x0d
              raise Error.new("HTTP1-LINE-END", "http1: bare LF in trailer section")
            end

            line_len = @line.bytesize - 1
            if line_len == 0
              @line.clear
              unless @trailer_block.nil?
                fields = Fields.new(@trailer_block)
                HTTP2::RequestFields.check_trailers(fields)
                @trailers = fields
              end
              @state = STATE_DONE
              return pos
            end
            parse_trailer_line(@line, line_len)
            @line.clear
          else
            if @line.bytesize > 0 && @line.getbyte(@line.bytesize - 1) == 0x0d
              raise Error.new("HTTP1-LINE-END", "http1: bare CR in trailer section")
            end

            @line << byte
          end
        end
        pos
      end

      #: (String, Integer) -> void
      def parse_trailer_line(line, finish)
        @trailer_count += 1
        raise Error.new("HTTP1-TRAILER-FIELDS", "http1: more than #{MAX_TRAILER_FIELDS} trailer fields") if @trailer_count > MAX_TRAILER_FIELDS

        pos = 0
        while pos < finish
          byte = line.getbyte(pos)
          break if byte == 0x3a
          raise Error.new("HTTP1-FIELD-NAME", "http1: invalid byte in trailer name") unless tchar?(byte)

          pos += 1
        end
        raise Error.new("HTTP1-FIELD-NAME", "http1: trailer line has no name or no colon") if pos == 0 || pos == finish

        name = line.byteslice(0, pos)
        i = 0
        while i < name.bytesize
          byte = name.getbyte(i)
          name.setbyte(i, byte + 0x20) if byte >= 0x41 && byte <= 0x5a
          i += 1
        end
        start = pos + 1
        start += 1 while start < finish && (line.getbyte(start) == 0x20 || line.getbyte(start) == 0x09)
        stop = finish
        stop -= 1 while stop > start && (line.getbyte(stop - 1) == 0x20 || line.getbyte(stop - 1) == 0x09)
        j = start
        while j < stop
          byte = line.getbyte(j)
          raise Error.new("HTTP1-FIELD-VALUE", "http1: control byte in trailer value") if (byte < 0x20 && byte != 0x09) || byte == 0x7f

          j += 1
        end
        @trailer_block ||= HTTP2::HPACK::Block.new
        @trailer_block.add_strings(name, line.byteslice(start, stop - start))
        nil
      end

      #: (Integer) -> bool
      def tchar?(byte)
        return true if (byte >= 0x30 && byte <= 0x39) || (byte >= 0x41 && byte <= 0x5a) || (byte >= 0x61 && byte <= 0x7a)

        byte == 0x21 || (byte >= 0x23 && byte <= 0x27) || byte == 0x2a || byte == 0x2b || byte == 0x2d || byte == 0x2e ||
          byte == 0x5e || byte == 0x5f || byte == 0x60 || byte == 0x7c || byte == 0x7e
      end
    end
  end
end
