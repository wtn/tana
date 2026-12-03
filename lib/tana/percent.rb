module Tana
  # Percent-decoding as WHATWG URL 1.3 defines it: "%" and two hex
  # digits are one byte, and another "%" stays as it is.
  module Percent
    # The decoded bytes of a byte range, as a UTF-8 String. With plus,
    # "+" becomes a space first. The caller checks valid_encoding?.
    #: (String, Integer, Integer, bool) -> String
    def self.decode(string, offset, length, plus)
      stop = offset + length
      position = offset
      while position < stop
        byte = string.getbyte(position)
        break if byte == 0x25 || (plus && byte == 0x2b)

        position += 1
      end
      return string.byteslice(offset, length).force_encoding(Encoding::UTF_8) if position == stop

      out = String.new(encoding: Encoding::BINARY, capacity: length)
      out.append_as_bytes(string.byteslice(offset, position - offset)) if position > offset
      while position < stop
        byte = string.getbyte(position)
        if byte == 0x25 && position + 2 < stop
          high = hex(string.getbyte(position + 1))
          low = hex(string.getbyte(position + 2))
          if high >= 0 && low >= 0
            out << ((high * 16) + low)
            position += 3
            next
          end
        end
        byte = 0x20 if plus && byte == 0x2b
        out << byte
        position += 1
      end
      out.force_encoding(Encoding::UTF_8)
    end

    # The value of a hex digit, or -1.
    #: (Integer) -> Integer
    def self.hex(byte)
      if byte >= 0x30 && byte <= 0x39
        byte - 0x30
      elsif byte >= 0x41 && byte <= 0x46
        byte - 0x37
      elsif byte >= 0x61 && byte <= 0x66
        byte - 0x57
      else
        -1
      end
    end
  end
end
