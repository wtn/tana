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

        # A nibble emits at most one symbol (the shortest code has five
        # bits). Each transition packs the next row and the symbol plus one.
        # The 16 transitions of each row come first, then one entry per
        # row: 1 when the row is valid padding, else 0. A row is the code
        # read so far and its bit count, packed as code << 6 | bits. The
        # Integer keys and the one Integer Array keep the table typed in
        # Spinel.
        def self.build_decoder
          rows = [0]
          offsets = { 0 => 0 }
          transitions = []
          row = 0
          while row < rows.length
            prefix = rows[row] >> 6
            length = rows[row] & 63
            16.times do |nibble|
              code = prefix
              bits = length
              emitted = 0
              3.downto(0) do |shift|
                code = (code << 1) | ((nibble >> shift) & 1)
                bits += 1
                index = code - FIRST[bits]
                next if index >= COUNTS[bits]

                emitted = SYMBOLS[OFFSETS[bits] + index] + 1
                code = 0
                bits = 0
              end
              state = (code << 6) | bits
              unless offsets.key?(state)
                offsets[state] = rows.length << 4
                rows << state
              end
              transitions << (offsets[state] | (emitted << 12))
            end
            row += 1
          end
          rows.each do |state|
            length = state & 63
            transitions << (length <= 7 && state >> 6 == (1 << length) - 1 ? 1 : 0)
          end
          transitions.freeze
        end

        DECODER = build_decoder
        # The index of the padding entry of row 0.
        PADDING_AT = DECODER.length / 17 * 16

        # Decodes input[offset, length] and appends the bytes to out, a
        # BINARY String.
        #: (String, Integer, Integer, String) -> void
        def self.decode(input, offset, length, out)
          row = 0
          position = offset
          stop = offset + length
          while position < stop
            byte = input.getbyte(position)
            shift = 4
            while shift >= 0
              step = DECODER[row | ((byte >> shift) & 15)]
              row = step & 0xfff
              symbol = step >> 12
              if symbol > 0
                raise Error.new("HPACK-HUFFMAN-EOS", "Huffman string contains the EOS symbol (RFC 7541 5.2)") if symbol == EOS + 1

                out << (symbol - 1)
              end
              shift -= 4
            end
            position += 1
          end
          return if DECODER[PADDING_AT + (row >> 4)] == 1

          raise Error.new("HPACK-HUFFMAN-PADDING", "invalid Huffman padding (RFC 7541 5.2)")
        end
      end
    end
  end
end
