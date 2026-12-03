require "tana/error"

module Tana
  module FieldValue
    # A parser for the Accept field (RFC 9110 12.5.1). A quality value
    # is an Integer of thousandths, 0 to 1000. One parser object is
    # reused for each request. The policy entries are in
    # docs/policy/accept.md.
    class Accept
      MAX_LENGTH = 1024
      MAX_ELEMENTS = 32
      SPAN = 4

      # The precedence of a media range (RFC 9110 12.5.1).
      ANY = 0
      TYPE = 1
      EXACT = 2
      PARAMETERS = 3

      EMPTY = "".freeze

      # The number of media ranges of the last value parsed, and 0
      # after a parse that raised.
      attr_reader :count #: Integer

      #: () -> void
      def initialize
        @value = EMPTY
        @spans = Array.new(MAX_ELEMENTS * SPAN, 0)
        @count = 0
        @quality = 1000
        @parameters = false
      end

      # Parses a field value, or the values of several fields joined
      # with a comma. Returns the number of media ranges.
      #: (String) -> Integer
      def parse(value)
        @count = 0
        @value = value
        stop = value.bytesize
        raise Error.new("ACCEPT-LENGTH", "Accept: longer than #{MAX_LENGTH} bytes") if stop > MAX_LENGTH

        position = 0
        count = 0
        while true
          position = skip_ows(value, position, stop)
          if position == stop || value.getbyte(position) == 0x2c
            raise Error.new("ACCEPT-EMPTY-ELEMENT", "Accept: empty list element at byte #{position}")
          end
          raise Error.new("ACCEPT-ELEMENTS", "Accept: more than #{MAX_ELEMENTS} elements") if count == MAX_ELEMENTS

          position = parse_range(value, position, stop, count)
          count += 1
          break if position == stop

          position += 1
        end
        @count = count
      end

      # The media range at index without its parameters, in lowercase.
      # Index 0 is the leftmost range.
      #: (Integer) -> String
      def range(index)
        raise IndexError, "Accept: no media range at index #{index}" if index < 0 || index >= @count

        @value.byteslice(@spans[index * SPAN], @spans[(index * SPAN) + 1]).downcase
      end

      # The weight of the media range at index, in thousandths.
      #: (Integer) -> Integer
      def quality(index)
        raise IndexError, "Accept: no media range at index #{index}" if index < 0 || index >= @count

        @spans[(index * SPAN) + 2]
      end

      # Whether the media range at index has a parameter other than q.
      #: (Integer) -> bool
      def parameters?(index)
        raise IndexError, "Accept: no media range at index #{index}" if index < 0 || index >= @count

        @spans[(index * SPAN) + 3] == PARAMETERS
      end

      # The weight in thousandths of a media type such as "text/html",
      # given in lowercase: the weight of the matching media range with
      # the highest precedence, and 0 with no match. A media range with
      # parameters matches no type.
      #: (String) -> Integer
      def quality_of(type)
        quality = 0
        best = -1
        index = 0
        while index < @count
          base = index * SPAN
          precedence = @spans[base + 3]
          if precedence > best && precedence != PARAMETERS && match?(type, @spans[base], @spans[base + 1], precedence)
            best = precedence
            quality = @spans[base + 2]
          end
          index += 1
        end
        quality
      end

      # The type with the highest weight among the types the app
      # offers, or nil when each has the weight 0. The first of two
      # types with the same weight wins.
      #: (Array[String]) -> String?
      def best(offers)
        best = nil
        quality = 0
        index = 0
        while index < offers.length
          offer = offers[index]
          weight = quality_of(offer)
          if weight > quality
            quality = weight
            best = offer
          end
          index += 1
        end
        best
      end

      private

      # Parses media-range [ weight ] at position and stores it.
      # Returns the position of the comma after it, or stop.
      #: (String, Integer, Integer, Integer) -> Integer
      def parse_range(value, position, stop, count)
        start = position
        position = skip_token(value, position, stop)
        if position == start || position == stop || value.getbyte(position) != 0x2f
          raise Error.new("ACCEPT-SYNTAX", "Accept: expected a type and \"/\" at byte #{position}")
        end

        type_length = position - start
        position += 1
        subtype = position
        position = skip_token(value, position, stop)
        if position == subtype
          raise Error.new("ACCEPT-SYNTAX", "Accept: expected a subtype at byte #{position}")
        end

        length = position - start
        precedence = EXACT
        if position - subtype == 1 && value.getbyte(subtype) == 0x2a
          precedence = type_length == 1 && value.getbyte(start) == 0x2a ? ANY : TYPE
        end
        if precedence != ANY && wildcard?(value, start, type_length)
          raise Error.new("ACCEPT-SYNTAX", "Accept: \"*\" in the type at byte #{start}")
        end
        if precedence == EXACT && wildcard?(value, subtype, position - subtype)
          raise Error.new("ACCEPT-SYNTAX", "Accept: \"*\" in the subtype at byte #{subtype}")
        end

        @quality = -1
        @parameters = false
        position = parse_parameters(value, position, stop)
        base = count * SPAN
        @spans[base] = start
        @spans[base + 1] = length
        @spans[base + 2] = @quality < 0 ? 1000 : @quality
        @spans[base + 3] = @parameters ? PARAMETERS : precedence
        position
      end

      # Parses *( OWS ";" OWS parameter ) at position, with q as the
      # weight. Returns the position of the comma after it, or stop.
      #: (String, Integer, Integer) -> Integer
      def parse_parameters(value, position, stop)
        while true
          position = skip_ows(value, position, stop)
          return position if position == stop || value.getbyte(position) == 0x2c
          if value.getbyte(position) != 0x3b
            raise Error.new("ACCEPT-SYNTAX", "Accept: expected \",\" or \";\" at byte #{position}")
          end

          position = skip_ows(value, position + 1, stop)
          start = position
          position = skip_token(value, position, stop)
          if position == start || position == stop || value.getbyte(position) != 0x3d
            raise Error.new("ACCEPT-SYNTAX", "Accept: expected a parameter name and \"=\" at byte #{position}")
          end

          weight = position - start == 1 && (value.getbyte(start) | 0x20) == 0x71
          position += 1
          if weight
            raise Error.new("ACCEPT-QVALUE", "Accept: second q parameter at byte #{start}") if @quality >= 0

            position = parse_qvalue(value, position, stop)
          else
            @parameters = true
            position = skip_value(value, position, stop)
          end
        end
      end

      # Reads a qvalue into @quality. Returns the position after it.
      #: (String, Integer, Integer) -> Integer
      def parse_qvalue(value, position, stop)
        start = position
        first = position < stop ? value.getbyte(position) : 0
        if first != 0x30 && first != 0x31
          raise Error.new("ACCEPT-QVALUE", "Accept: expected a qvalue at byte #{start}")
        end

        quality = (first - 0x30) * 1000
        position += 1
        if position < stop && value.getbyte(position) == 0x2e
          position += 1
          scale = 100
          while position < stop && scale > 0
            byte = value.getbyte(position)
            break if byte < 0x30 || byte > 0x39

            quality += (byte - 0x30) * scale
            scale /= 10
            position += 1
          end
        end
        if quality > 1000 || (position < stop && tchar?(value.getbyte(position)))
          raise Error.new("ACCEPT-QVALUE", "Accept: expected a qvalue at byte #{start}")
        end

        @quality = quality
        position
      end

      # The position after a token or a quoted-string at position.
      #: (String, Integer, Integer) -> Integer
      def skip_value(value, position, stop)
        if position < stop && value.getbyte(position) == 0x22
          position += 1
          while position < stop
            byte = value.getbyte(position)
            return position + 1 if byte == 0x22
            if byte == 0x5c || byte >= 0x7f || (byte < 0x20 && byte != 0x09)
              raise Error.new("ACCEPT-QUOTED-STRING", "Accept: byte #{byte} in a quoted-string at byte #{position}")
            end

            position += 1
          end
          raise Error.new("ACCEPT-QUOTED-STRING", "Accept: quoted-string with no closing quote")
        end
        start = position
        position = skip_token(value, position, stop)
        if position == start
          raise Error.new("ACCEPT-SYNTAX", "Accept: expected a parameter value at byte #{position}")
        end

        position
      end

      # Whether a media range matches a lowercase media type.
      #: (String, Integer, Integer, Integer) -> bool
      def match?(type, offset, length, precedence)
        return true if precedence == ANY

        compared = precedence == TYPE ? length - 1 : length
        return false if precedence == EXACT && type.bytesize != length
        return false if type.bytesize < compared

        index = 0
        while index < compared
          byte = @value.getbyte(offset + index)
          byte += 0x20 if byte >= 0x41 && byte <= 0x5a
          offered = type.getbyte(index)
          offered += 0x20 if offered >= 0x41 && offered <= 0x5a
          return false if byte != offered

          index += 1
        end
        true
      end

      #: (String, Integer, Integer) -> bool
      def wildcard?(value, offset, length)
        index = 0
        while index < length
          return true if value.getbyte(offset + index) == 0x2a

          index += 1
        end
        false
      end

      #: (String, Integer, Integer) -> Integer
      def skip_token(value, position, stop)
        position += 1 while position < stop && tchar?(value.getbyte(position))
        position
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
