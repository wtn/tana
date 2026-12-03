module Tana
  module FieldValue
    # The IP address syntax of RFC 3986 3.2.2 for a byte range of a
    # String.
    module Address
      # IPv4address: four decimal octets of 0 to 255, with no leading
      # zero on an octet of two or three digits.
      #: (String, Integer, Integer) -> bool
      def self.ipv4?(string, offset, length)
        stop = offset + length
        position = offset
        octets = 0
        while true
          digits = 0
          octet = 0
          first = 0
          while position < stop
            byte = string.getbyte(position)
            break if byte < 0x30 || byte > 0x39

            first = byte if digits == 0
            octet = (octet * 10) + byte - 0x30
            digits += 1
            return false if digits > 3

            position += 1
          end
          return false if digits == 0 || octet > 255
          return false if digits > 1 && first == 0x30

          octets += 1
          return octets == 4 if position == stop
          return false if octets == 4 || string.getbyte(position) != 0x2e

          position += 1
        end
      end

      # IPv6address: eight groups of one to four hex digits, or fewer
      # groups with one "::", and an IPv4address in place of the last
      # two groups. A zone id is not part of IPv6address.
      #: (String, Integer, Integer) -> bool
      def self.ipv6?(string, offset, length)
        return false if length < 2

        stop = offset + length
        position = offset
        groups = 0
        compressed = false
        if string.getbyte(position) == 0x3a
          return false if string.getbyte(position + 1) != 0x3a

          compressed = true
          position += 2
          return true if position == stop
        end
        while true
          start = position
          position += 1 while position < stop && hex?(string.getbyte(position))
          digits = position - start
          return false if digits == 0

          if position < stop && string.getbyte(position) == 0x2e
            return false unless ipv4?(string, start, stop - start)

            groups += 2
            break
          end
          return false if digits > 4

          groups += 1
          break if position == stop
          return false if string.getbyte(position) != 0x3a

          position += 1
          return false if position == stop
          next if string.getbyte(position) != 0x3a
          return false if compressed

          compressed = true
          position += 1
          break if position == stop
        end
        compressed ? groups <= 7 : groups == 8
      end

      #: (Integer) -> bool
      def self.hex?(byte)
        (byte >= 0x30 && byte <= 0x39) || (byte >= 0x41 && byte <= 0x46) || (byte >= 0x61 && byte <= 0x66)
      end
    end
  end
end
