require "tana/error"
require "tana/field_value/address"

module Tana
  module FieldValue
    # A parser for the X-Forwarded-For field: a comma-separated list of
    # IP addresses. The proxy in front of Tana adds its address last.
    # One parser object is reused for each request. The policy entries
    # are in docs/policy/forwarded.md.
    class XForwardedFor
      COMMA = ",".freeze
      MAX_ELEMENTS = 16
      MAX_LENGTH = 2048
      EMPTY = "".freeze

      # The number of addresses of the last value parsed, and 0 after a
      # parse that raised.
      attr_reader :count #: Integer

      #: () -> void
      def initialize
        @value = EMPTY
        @offsets = Array.new(MAX_ELEMENTS, 0)
        @lengths = Array.new(MAX_ELEMENTS, 0)
        @count = 0
      end

      # Parses a field value, or the values of several fields joined
      # with a comma. Returns the number of addresses.
      #: (String) -> Integer
      def parse(value)
        @count = 0
        @value = value
        stop = value.bytesize
        raise Error.new("XFF-LENGTH", "X-Forwarded-For: longer than #{MAX_LENGTH} bytes") if stop > MAX_LENGTH

        position = 0
        count = 0
        while true
          position += 1 while position < stop && ows?(value.getbyte(position))
          start = position
          comma = value.byteindex(COMMA, position)
          position = comma.nil? ? stop : comma
          last = position
          last -= 1 while last > start && ows?(value.getbyte(last - 1))
          length = last - start
          raise Error.new("XFF-EMPTY-ELEMENT", "X-Forwarded-For: empty list element at byte #{start}") if length == 0
          if count == MAX_ELEMENTS
            raise Error.new("XFF-ELEMENTS", "X-Forwarded-For: more than #{MAX_ELEMENTS} elements")
          end
          unless Address.ipv4?(value, start, length) || Address.ipv6?(value, start, length)
            raise Error.new("XFF-ADDRESS", "X-Forwarded-For: the element at byte #{start} is not an IP address")
          end

          @offsets[count] = start
          @lengths[count] = length
          count += 1
          break if position == stop

          position += 1
        end
        @count = count
      end

      # The address at index, where 0 is the leftmost address and
      # count - 1 is the address that the nearest proxy added.
      #: (Integer) -> String
      def address(index)
        raise IndexError, "X-Forwarded-For: no address at index #{index}" if index < 0 || index >= @count

        @value.byteslice(@offsets[index], @lengths[index])
      end

      private

      #: (Integer) -> bool
      def ows?(byte)
        byte == 0x20 || byte == 0x09
      end
    end
  end
end
