require "tana/error"

module Tana
  class Server
    # A list of IP addresses and prefixes (192.0.2.7, 10.0.0.0/8, ::1,
    # 2001:db8::/32), parsed once, and the test of an address against
    # the list by value. An IPv4-mapped IPv6 address is its IPv4
    # address, in an entry and in an address under test.
    class Networks
      # One parsed address: four 32-bit words, of which an IPv4 address
      # uses the first.
      class Address
        # 4 for IPv4, 16 for IPv6, 0 before a parse.
        attr_reader :size #: Integer
        attr_reader :a #: Integer
        attr_reader :b #: Integer
        attr_reader :c #: Integer
        attr_reader :d #: Integer
        # True for an IPv4 address that was written as an IPv4-mapped
        # IPv6 address.
        attr_reader :mapped #: bool

        #: () -> void
        def initialize
          @size = 0
          @a = 0
          @b = 0
          @c = 0
          @d = 0
          @mapped = false
        end

        # Parses length bytes of text from offset. False for text that
        # is no IPv4 address and no IPv6 address: a zone id, brackets
        # and a port are not part of an address.
        #: (String, Integer, Integer) -> bool
        def parse(text, offset, length)
          @size = 0
          @mapped = false
          return false if length <= 0

          stop = offset + length
          position = offset
          colon = false
          while position < stop
            colon = true if text.getbyte(position) == 0x3a
            position += 1
          end
          unless colon
            value = Networks.ipv4(text, offset, stop)
            return false if value < 0

            store4(value)
            return true
          end
          parse6(text, offset, stop)
        end

        private

        #: (Integer) -> void
        def store4(value)
          @size = 4
          @a = value
          @b = 0
          @c = 0
          @d = 0
        end

        #: (String, Integer, Integer) -> bool
        def parse6(text, offset, stop)
          groups = Array.new(8, 0)
          count = 0
          gap = -1
          position = offset
          if text.getbyte(position) == 0x3a
            return false if position + 1 >= stop || text.getbyte(position + 1) != 0x3a

            gap = 0
            position += 2
          end
          while position < stop
            return false if count == 8

            start = position
            value = 0
            while position < stop
              digit = Networks.hex(text.getbyte(position))
              break if digit < 0

              value = (value << 4) | digit
              position += 1
              return false if position - start > 4
            end
            if position < stop && text.getbyte(position) == 0x2e
              # The last 32 bits written as an IPv4 address.
              return false if count > 6

              tail = Networks.ipv4(text, start, stop)
              return false if tail < 0

              groups[count] = tail >> 16
              groups[count + 1] = tail & 0xffff
              count += 2
              position = stop
              break
            end
            return false if position == start

            groups[count] = value
            count += 1
            break if position == stop
            return false if text.getbyte(position) != 0x3a

            position += 1
            return false if position == stop

            if text.getbyte(position) == 0x3a
              return false if gap >= 0

              gap = count
              position += 1
            end
          end
          if gap < 0
            return false if count != 8
          else
            return false if count >= 8

            # The groups after "::" move to the end.
            moved = count - gap
            i = 0
            while i < moved
              groups[7 - i] = groups[count - 1 - i]
              i += 1
            end
            i = gap
            while i < 8 - moved
              groups[i] = 0
              i += 1
            end
          end
          if groups[0] == 0 && groups[1] == 0 && groups[2] == 0 && groups[3] == 0 && groups[4] == 0 && groups[5] == 0xffff
            store4((groups[6] << 16) | groups[7])
            @mapped = true
            return true
          end
          @size = 16
          @a = (groups[0] << 16) | groups[1]
          @b = (groups[2] << 16) | groups[3]
          @c = (groups[4] << 16) | groups[5]
          @d = (groups[6] << 16) | groups[7]
          true
        end
      end

      # The value of a hex digit, or -1.
      #: (Integer) -> Integer
      def self.hex(byte)
        return byte - 0x30 if byte >= 0x30 && byte <= 0x39
        return byte - 0x57 if byte >= 0x61 && byte <= 0x66
        return byte - 0x37 if byte >= 0x41 && byte <= 0x46

        -1
      end

      # The 32 bits of the IPv4 address in text from offset to stop:
      # four decimal octets with no leading zero. -1 for other text.
      #: (String, Integer, Integer) -> Integer
      def self.ipv4(text, offset, stop)
        value = 0
        octets = 0
        position = offset
        while octets < 4
          start = position
          octet = 0
          while position < stop
            byte = text.getbyte(position)
            break if byte < 0x30 || byte > 0x39

            octet = octet * 10 + byte - 0x30
            position += 1
            return -1 if position - start > 3
          end
          digits = position - start
          return -1 if digits == 0 || octet > 255 || (digits > 1 && text.getbyte(start) == 0x30)

          value = (value << 8) | (octet & 0xff)
          octets += 1
          return octets == 4 ? value : -1 if position == stop
          return -1 if octets == 4 || text.getbyte(position) != 0x2e

          position += 1
        end
        -1
      end

      # entries are addresses and prefixes as text. Raises Tana::Error
      # with the rule PROXY-ADDRESS for an entry that is neither.
      #: (Array[String]) -> void
      def initialize(entries)
        @sizes = []
        @bits = []
        @words = []
        address = Address.new
        entries.each do |entry|
          slash = entry.index("/")
          length = slash.nil? ? entry.bytesize : slash
          raise Networks.error(entry) unless address.parse(entry, 0, length)

          full = address.size * 8
          bits = full
          unless slash.nil?
            bits = Networks.prefix_length(entry, slash + 1)
            # A prefix of an IPv4-mapped address counts its 96 fixed bits.
            bits -= 96 if address.mapped
            raise Networks.error(entry) if bits < 0 || bits > full
          end
          @sizes << address.size
          @bits << bits
          @words << address.a << address.b << address.c << address.d
        end
      end

      #: () -> Integer
      def count
        @sizes.length
      end

      # True when the address, as text, is one of the addresses or is
      # inside one of the prefixes. False for text that is no address.
      #: (String) -> bool
      def include?(text)
        return false if @sizes.empty?

        address = Address.new
        return false unless address.parse(text, 0, text.bytesize)

        i = 0
        while i < @sizes.length
          return true if @sizes[i] == address.size && inside?(address, i)

          i += 1
        end
        false
      end

      # The decimal prefix length from offset to the end of the entry,
      # or -1.
      #: (String, Integer) -> Integer
      def self.prefix_length(entry, offset)
        stop = entry.bytesize
        return -1 if offset >= stop || stop - offset > 3 || (stop - offset > 1 && entry.getbyte(offset) == 0x30)

        value = 0
        position = offset
        while position < stop
          byte = entry.getbyte(position)
          return -1 if byte < 0x30 || byte > 0x39

          value = value * 10 + byte - 0x30
          position += 1
        end
        value
      end

      #: (String) -> Error
      def self.error(entry)
        Error.new("PROXY-ADDRESS", "proxy: #{entry.inspect} is no IP address and no prefix such as 10.0.0.0/8 or 2001:db8::/32")
      end

      # True when two 32-bit words have the same first bits bits.
      #: (Integer, Integer, Integer) -> bool
      def self.same?(left, right, bits)
        return true if bits <= 0
        return left == right if bits >= 32

        (left >> (32 - bits)) == (right >> (32 - bits))
      end

      private

      #: (Address, Integer) -> bool
      def inside?(address, i)
        bits = @bits[i]
        base = i * 4
        return false unless Networks.same?(address.a, @words[base], bits)
        return true if bits <= 32
        return false unless Networks.same?(address.b, @words[base + 1], bits - 32)
        return true if bits <= 64
        return false unless Networks.same?(address.c, @words[base + 2], bits - 64)
        return true if bits <= 96

        Networks.same?(address.d, @words[base + 3], bits - 96)
      end
    end
  end
end
