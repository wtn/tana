require "tana/error"
require "tana/field_value/address"

module Tana
  module FieldValue
    # A parser for the Forwarded field (RFC 7239). The proxy in front of
    # Tana adds its element last, so the server reads the elements from
    # the right. One parser object is reused for each request. The
    # policy entries are in docs/policy/forwarded.md.
    class Forwarded
      MAX_ELEMENTS = 16
      MAX_EMPTY_ELEMENTS = 16
      MAX_LENGTH = 2048

      FOR = 0
      BY = 1
      PROTO = 2
      HOST = 3
      PARAMETERS = 4

      FOR_NAME = "for".freeze
      BY_NAME = "by".freeze
      PROTO_NAME = "proto".freeze
      HOST_NAME = "host".freeze
      UNKNOWN = "unknown".freeze
      HTTP = "http".freeze
      HTTPS = "https".freeze
      EMPTY = "".freeze

      # The number of elements of the last value parsed, and 0 after a
      # parse that raised.
      attr_reader :count #: Integer

      #: () -> void
      def initialize
        @value = EMPTY
        @offsets = Array.new(MAX_ELEMENTS * PARAMETERS, -1)
        @lengths = Array.new(MAX_ELEMENTS * PARAMETERS, 0)
        @count = 0
      end

      # Parses a field value, or the values of several fields joined
      # with a comma. Ignores up to MAX_EMPTY_ELEMENTS empty list
      # elements (RFC 9110 5.6.1.2). Returns the number of elements.
      #: (String) -> Integer
      def parse(value)
        @count = 0
        @value = value
        stop = value.bytesize
        raise Error.new("FORWARDED-LENGTH", "Forwarded: longer than #{MAX_LENGTH} bytes") if stop > MAX_LENGTH

        position = 0
        count = 0
        empty_count = 0
        while true
          position = skip_ows(value, position, stop)
          if position == stop
            if count > 0
              empty_count += 1
              if empty_count > MAX_EMPTY_ELEMENTS
                raise Error.new("FORWARDED-EMPTY-ELEMENT", "Forwarded: more than #{MAX_EMPTY_ELEMENTS} empty list elements")
              end
            end
            break
          end
          if value.getbyte(position) == 0x2c
            empty_count += 1
            if empty_count > MAX_EMPTY_ELEMENTS
              raise Error.new("FORWARDED-EMPTY-ELEMENT", "Forwarded: more than #{MAX_EMPTY_ELEMENTS} empty list elements")
            end
            position += 1
            next
          end
          if count == MAX_ELEMENTS
            raise Error.new("FORWARDED-ELEMENTS", "Forwarded: more than #{MAX_ELEMENTS} elements")
          end

          position = parse_element(value, position, stop, count)
          count += 1
          position = skip_ows(value, position, stop)
          break if position == stop
          if value.getbyte(position) != 0x2c
            raise Error.new("FORWARDED-SYNTAX", "Forwarded: expected \",\" at byte #{position}")
          end

          position += 1
        end
        @count = count
      end

      # The for, by, proto and host values of the element at index, with
      # quotes removed. Index 0 is the leftmost element. nil for an
      # absent parameter.
      #: (Integer) -> String?
      def for(index)
        parameter(index, FOR)
      end

      #: (Integer) -> String?
      def by(index)
        parameter(index, BY)
      end

      #: (Integer) -> String?
      def proto(index)
        parameter(index, PROTO)
      end

      #: (Integer) -> String?
      def host(index)
        parameter(index, HOST)
      end

      # The IP address of the for node of the element at index, with
      # brackets and port removed. nil for an absent for parameter, for
      # "unknown" and for an obfuscated identifier.
      #: (Integer) -> String?
      def for_address(index)
        return nil if index < 0 || index >= @count

        offset = @offsets[(index * PARAMETERS) + FOR]
        return nil if offset < 0

        stop = offset + @lengths[(index * PARAMETERS) + FOR]
        first = @value.getbyte(offset)
        if first == 0x5b
          offset += 1
          position = offset
          position += 1 while @value.getbyte(position) != 0x5d
          return @value.byteslice(offset, position - offset)
        end
        return nil if first < 0x30 || first > 0x39

        position = offset
        position += 1 while position < stop && @value.getbyte(position) != 0x3a
        @value.byteslice(offset, position - offset)
      end

      private

      #: (Integer, Integer) -> String?
      def parameter(index, id)
        return nil if index < 0 || index >= @count

        offset = @offsets[(index * PARAMETERS) + id]
        return nil if offset < 0

        @value.byteslice(offset, @lengths[(index * PARAMETERS) + id])
      end

      # forwarded-element of RFC 7239 section 4 with no empty pair.
      # Returns the position after the element.
      #: (String, Integer, Integer, Integer) -> Integer
      def parse_element(value, position, stop, element)
        base = element * PARAMETERS
        id = 0
        while id < PARAMETERS
          @offsets[base + id] = -1
          id += 1
        end
        while true
          start = position
          position = skip_token(value, position, stop)
          if position == start
            if position == stop || pair_end?(value.getbyte(position))
              raise Error.new("FORWARDED-EMPTY-PAIR", "Forwarded: empty pair at byte #{position}")
            end

            raise Error.new("FORWARDED-SYNTAX", "Forwarded: expected a parameter name at byte #{position}")
          end
          id = parameter_id(value, start, position - start)
          if position == stop || value.getbyte(position) != 0x3d
            raise Error.new("FORWARDED-SYNTAX", "Forwarded: expected \"=\" at byte #{position}")
          end

          position += 1
          if position < stop && value.getbyte(position) == 0x22
            offset = position + 1
            position = skip_quoted(value, offset, stop)
            length = position - offset
            position += 1
          else
            offset = position
            position = skip_token(value, position, stop)
            length = position - offset
            if position < stop && node_delimiter?(value.getbyte(position))
              raise Error.new("FORWARDED-UNQUOTED", "Forwarded: a value with \":\", \"[\" or \"]\" outside a quoted-string at byte #{position} (RFC 7239 section 6)")
            end
            raise Error.new("FORWARDED-SYNTAX", "Forwarded: expected a value at byte #{position}") if length == 0
          end
          if id >= 0
            if @offsets[base + id] >= 0
              raise Error.new("FORWARDED-REPEATED", "Forwarded: a parameter occurs twice in the element at byte #{start} (RFC 7239 section 4)")
            end

            check(id, value, offset, length)
            @offsets[base + id] = offset
            @lengths[base + id] = length
          end
          return position if position == stop

          byte = value.getbyte(position)
          return position if byte == 0x2c || byte == 0x20 || byte == 0x09
          if byte != 0x3b
            raise Error.new("FORWARDED-SYNTAX", "Forwarded: expected \";\" or \",\" at byte #{position}")
          end

          position += 1
        end
      end

      #: (Integer, String, Integer, Integer) -> void
      def check(id, value, offset, length)
        if id == PROTO
          unless same?(value, offset, length, HTTP) || same?(value, offset, length, HTTPS)
            raise Error.new("FORWARDED-PROTO", "Forwarded: proto at byte #{offset} is not http or https")
          end
        elsif id == HOST
          unless host?(value, offset, length)
            raise Error.new("FORWARDED-HOST", "Forwarded: host at byte #{offset} is not a Host value (RFC 7239 section 5.3)")
          end
        else
          unless node?(value, offset, length)
            raise Error.new("FORWARDED-NODE", "Forwarded: the value at byte #{offset} is not a node (RFC 7239 section 6)")
          end
        end
      end

      # The position after a token (RFC 9110 5.6.2), which is the start
      # position when no tchar is there.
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
            raise Error.new("FORWARDED-QUOTED-PAIR", "Forwarded: quoted-pair at byte #{position}")
          end
          if byte >= 0x80
            raise Error.new("FORWARDED-OBS-TEXT", "Forwarded: byte 0x#{byte.to_s(16)} in a quoted-string at byte #{position}")
          end
          if byte == 0x7f || (byte < 0x20 && byte != 0x09)
            raise Error.new("FORWARDED-QUOTED-STRING", "Forwarded: byte 0x#{byte.to_s(16)} in a quoted-string at byte #{position} (RFC 9110 5.6.4)")
          end

          position += 1
        end
        raise Error.new("FORWARDED-QUOTED-STRING", "Forwarded: quoted-string without a closing quote (RFC 9110 5.6.4)")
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

      # FOR, BY, PROTO or HOST, and -1 for an extension parameter.
      #: (String, Integer, Integer) -> Integer
      def parameter_id(value, offset, length)
        return FOR if equal_ignoring_case?(value, offset, length, FOR_NAME)
        return BY if equal_ignoring_case?(value, offset, length, BY_NAME)
        return PROTO if equal_ignoring_case?(value, offset, length, PROTO_NAME)
        return HOST if equal_ignoring_case?(value, offset, length, HOST_NAME)

        -1
      end

      # node of RFC 7239 section 6.
      #: (String, Integer, Integer) -> bool
      def node?(value, offset, length)
        return false if length == 0

        stop = offset + length
        position = offset
        if value.getbyte(offset) == 0x5b
          position += 1 while position < stop && value.getbyte(position) != 0x5d
          return false if position == stop
          return false unless Address.ipv6?(value, offset + 1, position - offset - 1)

          position += 1
        else
          position += 1 while position < stop && value.getbyte(position) != 0x3a
          name = position - offset
          unless Address.ipv4?(value, offset, name) || equal_ignoring_case?(value, offset, name, UNKNOWN) ||
                 obfuscated?(value, offset, name)
            return false
          end
        end
        return true if position == stop
        return false if value.getbyte(position) != 0x3a

        position += 1
        port?(value, position, stop - position) || obfuscated?(value, position, stop - position)
      end

      # Host of RFC 9110 7.2 with the host forms Tana accepts: an IPv6
      # address in brackets or a reg-name of one byte or more, and a
      # port of 1 to 5 digits.
      #: (String, Integer, Integer) -> bool
      def host?(value, offset, length)
        return false if length == 0

        stop = offset + length
        position = offset
        if value.getbyte(offset) == 0x5b
          position += 1 while position < stop && value.getbyte(position) != 0x5d
          return false if position == stop
          return false unless Address.ipv6?(value, offset + 1, position - offset - 1)

          position += 1
        else
          while position < stop
            byte = value.getbyte(position)
            break if byte == 0x3a

            if byte == 0x25
              return false if position + 2 >= stop
              return false unless Address.hex?(value.getbyte(position + 1)) && Address.hex?(value.getbyte(position + 2))

              position += 2
            elsif !reg_name?(byte)
              return false
            end
            position += 1
          end
          return false if position == offset
        end
        return true if position == stop
        return false if value.getbyte(position) != 0x3a

        position += 1
        port?(value, position, stop - position)
      end

      # obfnode and obfport of RFC 7239 section 6.
      #: (String, Integer, Integer) -> bool
      def obfuscated?(value, offset, length)
        return false if length < 2 || value.getbyte(offset) != 0x5f

        i = 1
        while i < length
          byte = value.getbyte(offset + i)
          return false unless alphanumeric?(byte) || byte == 0x2e || byte == 0x5f || byte == 0x2d

          i += 1
        end
        true
      end

      #: (String, Integer, Integer) -> bool
      def port?(value, offset, length)
        return false if length < 1 || length > 5

        i = 0
        while i < length
          byte = value.getbyte(offset + i)
          return false if byte < 0x30 || byte > 0x39

          i += 1
        end
        true
      end

      #: (String, Integer, Integer, String) -> bool
      def same?(value, offset, length, text)
        return false if length != text.bytesize

        i = 0
        while i < length
          return false if value.getbyte(offset + i) != text.getbyte(i)

          i += 1
        end
        true
      end

      # text is in lowercase.
      #: (String, Integer, Integer, String) -> bool
      def equal_ignoring_case?(value, offset, length, text)
        return false if length != text.bytesize

        i = 0
        while i < length
          byte = value.getbyte(offset + i)
          byte += 0x20 if byte >= 0x41 && byte <= 0x5a
          return false if byte != text.getbyte(i)

          i += 1
        end
        true
      end

      #: (Integer) -> bool
      def pair_end?(byte)
        byte == 0x3b || byte == 0x2c || byte == 0x20 || byte == 0x09
      end

      #: (Integer) -> bool
      def node_delimiter?(byte)
        byte == 0x3a || byte == 0x5b || byte == 0x5d
      end

      #: (Integer) -> bool
      def alphanumeric?(byte)
        (byte >= 0x30 && byte <= 0x39) || (byte >= 0x41 && byte <= 0x5a) || (byte >= 0x61 && byte <= 0x7a)
      end

      # tchar of RFC 9110 5.6.2.
      #: (Integer) -> bool
      def tchar?(byte)
        return true if alphanumeric?(byte)

        byte == 0x21 || (byte >= 0x23 && byte <= 0x27) || byte == 0x2a || byte == 0x2b || byte == 0x2d || byte == 0x2e ||
          byte == 0x5e || byte == 0x5f || byte == 0x60 || byte == 0x7c || byte == 0x7e
      end

      # unreserved and sub-delims of RFC 3986.
      #: (Integer) -> bool
      def reg_name?(byte)
        return true if alphanumeric?(byte)

        byte == 0x2d || byte == 0x2e || byte == 0x5f || byte == 0x7e || byte == 0x21 || byte == 0x24 ||
          (byte >= 0x26 && byte <= 0x2c) || byte == 0x3b || byte == 0x3d
      end
    end
  end
end
