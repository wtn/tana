require "tana/error"

module Tana
  module FieldValue
    # A parser for the Content-Type field: the media-type of RFC 9110
    # 8.3.1. One parser object is reused for each request. The policy
    # entries are in docs/policy/content_type.md.
    class ContentType
      MAX_LENGTH = 256
      MAX_PARAMETERS = 8
      SPAN = 4

      EMPTY = "".freeze
      CHARSET = "charset".freeze
      BOUNDARY = "boundary".freeze
      # The labels of UTF-8 in WHATWG Encoding 4.2.
      UTF8_LABELS = ["utf-8", "utf8", "unicode-1-1-utf-8", "unicode11utf8", "unicode20utf8", "x-unicode20utf8"].freeze

      # The number of parameters of the last value parsed, and 0 after
      # a parse that raised.
      attr_reader :count #: Integer

      #: () -> void
      def initialize
        @value = EMPTY
        @type_length = 0
        @subtype_length = 0
        @spans = Array.new(MAX_PARAMETERS * SPAN, 0)
        @count = 0
      end

      # Parses a field value. Returns the number of parameters.
      #: (String) -> Integer
      def parse(value)
        @count = 0
        @type_length = 0
        @subtype_length = 0
        @value = value
        stop = value.bytesize
        raise Error.new("CONTENT-TYPE-LENGTH", "Content-Type: longer than #{MAX_LENGTH} bytes") if stop > MAX_LENGTH

        slash = skip_token(value, 0, stop)
        if slash == 0 || slash == stop || value.getbyte(slash) != 0x2f
          raise Error.new("CONTENT-TYPE-SYNTAX", "Content-Type: expected a type and \"/\" at byte #{slash}")
        end

        position = skip_token(value, slash + 1, stop)
        if position == slash + 1
          raise Error.new("CONTENT-TYPE-SYNTAX", "Content-Type: expected a subtype at byte #{position}")
        end

        subtype_length = position - slash - 1
        count = 0
        while true
          after = skip_ows(value, position, stop)
          break if after == stop && after == position
          if after == stop || value.getbyte(after) != 0x3b
            position = after
            raise Error.new("CONTENT-TYPE-SYNTAX", "Content-Type: expected \";\" at byte #{position}")
          end

          position = skip_ows(value, after + 1, stop)
          if position == stop || value.getbyte(position) == 0x3b
            raise Error.new("CONTENT-TYPE-EMPTY-PARAMETER", "Content-Type: empty parameter at byte #{position}")
          end
          if count == MAX_PARAMETERS
            raise Error.new("CONTENT-TYPE-PARAMETERS", "Content-Type: more than #{MAX_PARAMETERS} parameters")
          end

          position = parse_parameter(value, position, stop, count)
          count += 1
        end
        @type_length = slash
        @subtype_length = subtype_length
        @count = count
      end

      # The type in lowercase, and "" after a parse that raised.
      #: () -> String
      def type
        @value.byteslice(0, @type_length).downcase
      end

      #: () -> String
      def subtype
        return EMPTY if @subtype_length == 0

        @value.byteslice(@type_length + 1, @subtype_length).downcase
      end

      # The type, "/" and the subtype in lowercase.
      #: () -> String
      def essence
        return EMPTY if @subtype_length == 0

        @value.byteslice(0, @type_length + 1 + @subtype_length).downcase
      end

      # The name of the parameter at index, in lowercase.
      #: (Integer) -> String
      def parameter_name(index)
        raise IndexError, "Content-Type: no parameter at index #{index}" if index < 0 || index >= @count

        @value.byteslice(@spans[index * SPAN], @spans[(index * SPAN) + 1]).downcase
      end

      # The value of the parameter at index, with quotes removed.
      #: (Integer) -> String
      def parameter_value(index)
        raise IndexError, "Content-Type: no parameter at index #{index}" if index < 0 || index >= @count

        @value.byteslice(@spans[(index * SPAN) + 2], @spans[(index * SPAN) + 3])
      end

      # The value of the parameter with the name, with quotes removed,
      # or nil. The name is given in lowercase.
      #: (String) -> String?
      def parameter(name)
        index = find(name)
        return nil if index < 0

        @value.byteslice(@spans[(index * SPAN) + 2], @spans[(index * SPAN) + 3])
      end

      #: () -> String?
      def charset
        parameter(CHARSET)
      end

      #: () -> String?
      def boundary
        parameter(BOUNDARY)
      end

      # Whether the charset parameter is absent or is a label of UTF-8.
      #: () -> bool
      def utf8?
        index = find(CHARSET)
        return true if index < 0

        offset = @spans[(index * SPAN) + 2]
        length = @spans[(index * SPAN) + 3]
        label = 0
        while label < UTF8_LABELS.length
          return true if same?(UTF8_LABELS[label], @value, offset, length)

          label += 1
        end
        false
      end

      private

      # Parses a parameter that starts at position and stores its
      # ranges. Returns the position after the value.
      #: (String, Integer, Integer, Integer) -> Integer
      def parse_parameter(value, position, stop, count)
        start = position
        position = skip_token(value, position, stop)
        if position == start || position == stop || value.getbyte(position) != 0x3d
          raise Error.new("CONTENT-TYPE-SYNTAX", "Content-Type: expected a parameter name and \"=\" at byte #{position}")
        end

        name_length = position - start
        index = 0
        while index < count
          if same_range?(value, start, name_length, @spans[index * SPAN], @spans[(index * SPAN) + 1])
            raise Error.new("CONTENT-TYPE-REPEATED", "Content-Type: repeated parameter at byte #{start}")
          end

          index += 1
        end
        position += 1
        if position < stop && value.getbyte(position) == 0x22
          value_start = position + 1
          position = skip_quoted(value, value_start, stop)
          value_length = position - value_start
          position += 1
        else
          value_start = position
          position = skip_token(value, position, stop)
          value_length = position - value_start
          if value_length == 0
            raise Error.new("CONTENT-TYPE-SYNTAX", "Content-Type: expected a parameter value at byte #{position}")
          end
        end
        base = count * SPAN
        @spans[base] = start
        @spans[base + 1] = name_length
        @spans[base + 2] = value_start
        @spans[base + 3] = value_length
        position
      end

      # The index of the parameter with the lowercase name, or -1.
      #: (String) -> Integer
      def find(name)
        index = 0
        while index < @count
          return index if same?(name, @value, @spans[index * SPAN], @spans[(index * SPAN) + 1])

          index += 1
        end
        -1
      end

      # Whether a byte range equals a lowercase String without case.
      #: (String, String, Integer, Integer) -> bool
      def same?(lowercase, value, offset, length)
        return false if lowercase.bytesize != length

        index = 0
        while index < length
          return false if lower(value.getbyte(offset + index)) != lowercase.getbyte(index)

          index += 1
        end
        true
      end

      #: (String, Integer, Integer, Integer, Integer) -> bool
      def same_range?(value, offset, length, other_offset, other_length)
        return false if length != other_length

        index = 0
        while index < length
          return false if lower(value.getbyte(offset + index)) != lower(value.getbyte(other_offset + index))

          index += 1
        end
        true
      end

      #: (Integer) -> Integer
      def lower(byte)
        byte >= 0x41 && byte <= 0x5a ? byte + 0x20 : byte
      end

      #: (String, Integer, Integer) -> Integer
      def skip_token(value, position, stop)
        position += 1 while position < stop && tchar?(value.getbyte(position))
        position
      end

      # The position of the closing quote of a quoted-string whose
      # content starts at position.
      #: (String, Integer, Integer) -> Integer
      def skip_quoted(value, position, stop)
        while position < stop
          byte = value.getbyte(position)
          return position if byte == 0x22
          if byte == 0x5c
            raise Error.new("CONTENT-TYPE-QUOTED-PAIR", "Content-Type: quoted-pair at byte #{position}")
          end
          if byte >= 0x80
            raise Error.new("CONTENT-TYPE-OBS-TEXT", "Content-Type: obs-text in a quoted-string at byte #{position}")
          end
          if (byte < 0x20 && byte != 0x09) || byte == 0x7f
            raise Error.new("CONTENT-TYPE-QUOTED-STRING", "Content-Type: control character in a quoted-string at byte #{position}")
          end

          position += 1
        end
        raise Error.new("CONTENT-TYPE-QUOTED-STRING", "Content-Type: quoted-string with no closing quote")
      end

      #: (String, Integer, Integer) -> Integer
      def skip_ows(value, position, stop)
        while position < stop
          byte = value.getbyte(position)
          break if byte != 0x20 && byte != 0x09

          position += 1
        end
        position
      end

      # tchar of RFC 9110 5.6.2.
      #: (Integer) -> bool
      def tchar?(byte)
        return true if (byte >= 0x30 && byte <= 0x39) || (byte >= 0x41 && byte <= 0x5a) || (byte >= 0x61 && byte <= 0x7a)

        byte == 0x21 || (byte >= 0x23 && byte <= 0x27) || byte == 0x2a || byte == 0x2b || byte == 0x2d || byte == 0x2e ||
          byte == 0x5e || byte == 0x5f || byte == 0x60 || byte == 0x7c || byte == 0x7e
      end
    end
  end
end
