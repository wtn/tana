require "tana/error"

module Tana
  module FieldValue
    # A parser for the Range field (RFC 9110 14.2). A value with one
    # byte range is parsed. A value with several ranges or with another
    # range unit is one that the server ignores. One parser object is
    # reused for each request. The policy entries are in
    # docs/policy/range.md.
    class Range
      MAX_LENGTH = 256
      MAX_DIGITS = 18

      IGNORED = 0
      BYTES = 1

      UNIT = "bytes".freeze

      # IGNORED or BYTES for the last value parsed, and IGNORED after a
      # parse that raised.
      attr_reader :kind #: Integer

      # The first-pos and the last-pos of an int-range. -1 for an absent
      # last-pos and for a suffix-range.
      attr_reader :first #: Integer
      attr_reader :last #: Integer

      # The suffix-length of a suffix-range, and -1 for an int-range.
      attr_reader :suffix #: Integer

      #: () -> void
      def initialize
        @kind = IGNORED
        @first = -1
        @last = -1
        @suffix = -1
        @number = 0
      end

      # Parses a field value. Returns BYTES for one byte range and
      # IGNORED for a value that the server ignores.
      #: (String) -> Integer
      def parse(value)
        @kind = IGNORED
        @first = -1
        @last = -1
        @suffix = -1
        stop = value.bytesize
        raise Error.new("RANGE-LENGTH", "Range: longer than #{MAX_LENGTH} bytes") if stop > MAX_LENGTH

        position = 0
        position += 1 while position < stop && tchar?(value.getbyte(position))
        if position == 0 || position == stop || value.getbyte(position) != 0x3d
          raise Error.new("RANGE-SYNTAX", "Range: expected a range unit and \"=\" at byte #{position}")
        end
        return other_unit(value, position + 1, stop) unless bytes?(value, position)

        position += 1
        first = -1
        last = -1
        suffix = -1
        count = 0
        while true
          if position < stop && value.getbyte(position) == 0x2d
            position = number(value, position + 1, stop)
            suffix = @number
          else
            position = number(value, position, stop)
            first = @number
            if position == stop || value.getbyte(position) != 0x2d
              raise Error.new("RANGE-SYNTAX", "Range: expected \"-\" at byte #{position}")
            end

            position += 1
            if position < stop && digit?(value.getbyte(position))
              position = number(value, position, stop)
              last = @number
              if last < first
                raise Error.new("RANGE-INVALID", "Range: last-pos #{last} is less than first-pos #{first}")
              end
            end
          end
          count += 1
          break if position == stop

          position = comma(value, position, stop)
        end
        return IGNORED if count > 1

        @first = first
        @last = last
        @suffix = suffix
        @kind = BYTES
      end

      # Whether the byte range selects a byte of a representation of
      # size bytes (RFC 9110 14.1.2).
      #: (Integer) -> bool
      def satisfiable?(size)
        return false if @kind != BYTES
        return @suffix > 0 && size > 0 if @suffix >= 0

        @first < size
      end

      # The offset of the first selected byte, or -1.
      #: (Integer) -> Integer
      def offset(size)
        return -1 unless satisfiable?(size)
        return @suffix < size ? size - @suffix : 0 if @suffix >= 0

        @first
      end

      # The number of selected bytes.
      #: (Integer) -> Integer
      def length(size)
        return 0 unless satisfiable?(size)
        return @suffix < size ? @suffix : size if @suffix >= 0
        return size - @first if @last < 0 || @last >= size

        @last - @first + 1
      end

      private

      # Checks the range-set of another unit: other-range elements with
      # commas between.
      #: (String, Integer, Integer) -> Integer
      def other_unit(value, position, stop)
        while true
          start = position
          while position < stop
            byte = value.getbyte(position)
            break if byte < 0x21 || byte > 0x7e || byte == 0x2c

            position += 1
          end
          if position == start
            raise Error.new("RANGE-SYNTAX", "Range: expected a range-spec at byte #{position}")
          end
          break if position == stop

          position = comma(value, position, stop)
        end
        IGNORED
      end

      # The position after OWS "," OWS.
      #: (String, Integer, Integer) -> Integer
      def comma(value, position, stop)
        position = skip_ows(value, position, stop)
        if position == stop || value.getbyte(position) != 0x2c
          raise Error.new("RANGE-SYNTAX", "Range: expected \",\" at byte #{position}")
        end

        skip_ows(value, position + 1, stop)
      end

      # Reads 1*DIGIT into @number. Returns the position after it.
      #: (String, Integer, Integer) -> Integer
      def number(value, position, stop)
        start = position
        position += 1 while position < stop && value.getbyte(position) == 0x30
        significant = position
        number = 0
        while position < stop && digit?(value.getbyte(position))
          number = (number * 10) + value.getbyte(position) - 0x30
          position += 1
          if position - significant > MAX_DIGITS
            raise Error.new("RANGE-POSITION", "Range: number of more than #{MAX_DIGITS} digits at byte #{start}")
          end
        end
        raise Error.new("RANGE-SYNTAX", "Range: expected a digit at byte #{position}") if position == start

        @number = number
        position
      end

      #: (String, Integer) -> bool
      def bytes?(value, length)
        return false if length != UNIT.bytesize

        index = 0
        while index < length
          byte = value.getbyte(index)
          byte += 0x20 if byte >= 0x41 && byte <= 0x5a
          return false if byte != UNIT.getbyte(index)

          index += 1
        end
        true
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

      #: (Integer) -> bool
      def digit?(byte)
        byte >= 0x30 && byte <= 0x39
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
