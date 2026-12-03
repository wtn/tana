require "tana/http2/field_name"

module Tana
  module FieldValue
    # Encodings supported by compression, sidecars and the asset cache.
    module AcceptEncoding
      FIELD = HTTP2::FieldName.id("accept-encoding")
      MAX_LENGTH = 1024
      MAX_ELEMENTS = 32
      ZSTD = 1
      BR = 2
      GZIP = 4
      DEFLATE = 8
      IDENTITY = 16
      CODINGS = { "zstd" => ZSTD, "br" => BR, "gzip" => GZIP, "deflate" => DEFLATE, "identity" => IDENTITY }.freeze
      WILDCARD = ZSTD | BR | GZIP | DEFLATE | IDENTITY

      # Check lengths before joining repeated fields.
      #: (Fields) -> Integer
      def self.parse(fields)
        block = fields.block
        index = block.find_id(FIELD, 0)
        return IDENTITY if index < 0

        length = 0
        while index >= 0
          length += block.value_length(index)
          return IDENTITY if length > MAX_LENGTH

          length += 2
          index = block.find_id(FIELD, index + 1)
        end
        scan(fields.get(FIELD))
      end

      #: (String) -> Integer
      def self.scan(value)
        explicit = 0
        allowed = 0
        default = IDENTITY
        count = 0
        pos = 0
        stop = value.bytesize
        while pos < stop
          count += 1
          return IDENTITY if count > MAX_ELEMENTS

          start = skip_ows(value, pos)
          pos = delimiter(value, start)
          last = pos
          last -= 1 while last > start && (value.getbyte(last - 1) == 32 || value.getbyte(last - 1) == 9)
          bit = coding(value, start, last - start)
          positive = true
          while pos < stop && value.getbyte(pos) == 59
            pos = skip_ows(value, pos + 1)
            quality = value.getbyte(pos) == 113 || value.getbyte(pos) == 81
            if quality
              pos = skip_ows(value, pos + 1)
              quality = value.getbyte(pos) == 61
            end
            start = pos + 1
            pos = delimiter(value, pos)
            positive = value.byteslice(start, pos - start).to_f > 0 if quality
          end
          if bit == WILDCARD
            default = positive ? WILDCARD : 0
          else
            explicit |= bit
            allowed = positive ? allowed | bit : allowed & ~bit
          end
          pos += 1
        end
        allowed | (default & ~explicit)
      end

      #: (String, Integer, Integer) -> Integer
      def self.coding(value, start, length)
        return WILDCARD if length == 1 && value.getbyte(start) == 42

        CODINGS.each do |token, bit|
          return bit if token.bytesize == length && HTTP2::FieldName.match_ci?(token, value, start, length)
        end
        0
      end

      #: (String, Integer) -> Integer
      def self.delimiter(value, pos)
        while pos < value.bytesize
          byte = value.getbyte(pos)
          break if byte == 44 || byte == 59

          pos += 1
        end
        pos
      end

      #: (String, Integer) -> Integer
      def self.skip_ows(value, pos)
        pos += 1 while value.getbyte(pos) == 32 || value.getbyte(pos) == 9
        pos
      end
    end
  end
end
