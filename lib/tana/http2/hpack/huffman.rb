require "tana/error"

module Tana
  module HTTP2
    module HPACK
      # The canonical Huffman code of RFC 7541 Appendix B. The table has
      # the code length of each symbol (256 is EOS), and the codes follow
      # from the lengths by the canonical assignment.
      module Huffman
        EOS = 256
        MAX_LENGTH = 30

        LENGTHS = [
          13, 23, 28, 28, 28, 28, 28, 28, 28, 24, 30, 28, 28, 30, 28, 28,
          28, 28, 28, 28, 28, 28, 30, 28, 28, 28, 28, 28, 28, 28, 28, 28,
          6, 10, 10, 12, 13, 6, 8, 11, 10, 10, 8, 11, 8, 6, 6, 6,
          5, 5, 5, 6, 6, 6, 6, 6, 6, 6, 7, 8, 15, 6, 12, 10,
          13, 6, 7, 7, 7, 7, 7, 7, 7, 7, 7, 7, 7, 7, 7, 7,
          7, 7, 7, 7, 7, 7, 7, 7, 8, 7, 8, 13, 19, 13, 14, 6,
          15, 5, 6, 5, 6, 5, 6, 6, 6, 5, 7, 7, 6, 6, 6, 5,
          6, 7, 6, 5, 5, 6, 7, 7, 7, 7, 7, 15, 11, 14, 13, 28,
          20, 22, 20, 20, 22, 22, 22, 23, 22, 23, 23, 23, 23, 23, 24, 23,
          24, 24, 22, 23, 24, 23, 23, 23, 23, 21, 22, 23, 22, 23, 23, 24,
          22, 21, 20, 22, 22, 23, 23, 21, 23, 22, 22, 24, 21, 22, 23, 23,
          21, 21, 22, 21, 23, 22, 23, 23, 20, 22, 22, 22, 23, 22, 22, 23,
          26, 26, 20, 19, 22, 23, 22, 25, 26, 26, 26, 27, 27, 26, 24, 25,
          19, 21, 26, 27, 27, 26, 27, 24, 21, 21, 26, 26, 28, 27, 27, 27,
          20, 24, 20, 21, 22, 21, 21, 23, 22, 22, 25, 25, 24, 24, 26, 23,
          26, 27, 26, 26, 27, 27, 27, 27, 27, 28, 27, 27, 27, 27, 27, 26,
          30,
        ].freeze

        # COUNTS[n]: symbols with an n-bit code. FIRST[n]: the code of the
        # first of them. OFFSETS[n]: its position in SYMBOLS, which lists
        # the symbols in code order.
        def self.build_counts
          counts = Array.new(MAX_LENGTH + 1, 0)
          LENGTHS.each { |length| counts[length] += 1 }
          counts
        end

        COUNTS = build_counts.freeze

        def self.build_first
          first = Array.new(MAX_LENGTH + 1, 0)
          code = 0
          length = 1
          while length <= MAX_LENGTH
            first[length] = code
            code = (code + COUNTS[length]) << 1
            length += 1
          end
          first
        end

        FIRST = build_first.freeze

        def self.build_offsets
          offsets = Array.new(MAX_LENGTH + 1, 0)
          total = 0
          length = 1
          while length <= MAX_LENGTH
            offsets[length] = total
            total += COUNTS[length]
            length += 1
          end
          offsets
        end

        OFFSETS = build_offsets.freeze

        def self.build_symbols
          symbols = Array.new(LENGTHS.length, 0)
          next_slot = OFFSETS.dup
          symbol = 0
          while symbol < LENGTHS.length
            length = LENGTHS[symbol]
            symbols[next_slot[length]] = symbol
            next_slot[length] += 1
            symbol += 1
          end
          symbols
        end

        SYMBOLS = build_symbols.freeze

        def self.build_codes
          codes = Array.new(LENGTHS.length, 0)
          next_code = FIRST.dup
          symbol = 0
          while symbol < LENGTHS.length
            length = LENGTHS[symbol]
            codes[symbol] = next_code[length]
            next_code[length] += 1
            symbol += 1
          end
          codes
        end

        CODES = build_codes.freeze

        # The length of the Huffman form of string, in bytes.
        #: (String) -> Integer
        def self.encoded_size(string)
          bits = 0
          i = 0
          size = string.bytesize
          while i < size
            bits += LENGTHS[string.getbyte(i)]
            i += 1
          end
          (bits + 7) >> 3
        end

        # Appends the Huffman form of string to out, a BINARY String.
        #: (String, String) -> void
        def self.encode(string, out)
          bits = 0
          count = 0
          i = 0
          size = string.bytesize
          while i < size
            byte = string.getbyte(i)
            bits = (bits << LENGTHS[byte]) | CODES[byte]
            count += LENGTHS[byte]
            while count >= 8
              count -= 8
              out << ((bits >> count) & 0xff)
            end
            bits &= (1 << count) - 1
            i += 1
          end
          # The padding is the most significant bits of EOS, which are ones.
          out << (((bits << (8 - count)) | (0xff >> count)) & 0xff) if count > 0
        end

        # Decodes input[offset, length] and appends the bytes to out, a
        # BINARY String.
        #: (String, Integer, Integer, String) -> void
        def self.decode(input, offset, length, out)
          code = 0
          bits = 0
          position = offset
          stop = offset + length
          while position < stop
            byte = input.getbyte(position)
            shift = 7
            while shift >= 0
              code = (code << 1) | ((byte >> shift) & 1)
              bits += 1
              index = code - FIRST[bits]
              if index < COUNTS[bits]
                symbol = SYMBOLS[OFFSETS[bits] + index]
                raise Error.new("HPACK-HUFFMAN-EOS", "Huffman string contains the EOS symbol (RFC 7541 5.2)") if symbol == EOS

                out << symbol
                code = 0
                bits = 0
              end
              shift -= 1
            end
            position += 1
          end
          raise Error.new("HPACK-HUFFMAN-PADDING", "Huffman padding is longer than 7 bits (RFC 7541 5.2)") if bits > 7
          return if code == (1 << bits) - 1

          raise Error.new("HPACK-HUFFMAN-PADDING", "Huffman padding is not a prefix of EOS (RFC 7541 5.2)")
        end
      end
    end
  end
end
