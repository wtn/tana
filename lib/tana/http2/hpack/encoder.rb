require "tana/http2/field_name"
require "tana/http2/hpack/encoder_table"
require "tana/http2/hpack/huffman"
require "tana/http2/hpack/static"

module Tana
  module HTTP2
    module HPACK
      # Encodes the header blocks of one connection. A header block is one
      # call of start followed by one call of field per field, in wire
      # order.
      class Encoder
        BINARY_NAMES = FieldName::NAMES.map { |name| name.b.freeze }.freeze

        attr_reader :table #: EncoderTable

        # max_table_size is the largest table this encoder uses. A
        # SETTINGS_HEADER_TABLE_SIZE of the peer above max_table_size
        # leaves the table at max_table_size.
        #: (?max_table_size: Integer, ?huffman: bool) -> void
        def initialize(max_table_size: 4096, huffman: true)
          @preferred = max_table_size
          @huffman = huffman
          @table = EncoderTable.new(max_table_size)
          @update_pending = false
          @lowest_size = max_table_size
        end

        # Call with the SETTINGS_HEADER_TABLE_SIZE of the peer. The next
        # header block starts with the size updates (RFC 7541 4.2).
        #: (Integer) -> void
        def max_table_size=(size)
          size = @preferred if size > @preferred
          return if size == @table.capacity && !@update_pending

          @lowest_size = size if !@update_pending || size < @lowest_size
          @update_pending = true
          @table.capacity = size
        end

        # Starts a header block: appends the pending size updates to out,
        # a BINARY String.
        #: (String) -> void
        def start(out)
          return unless @update_pending

          integer(out, @lowest_size, 5, 0x20) if @lowest_size < @table.capacity
          integer(out, @table.capacity, 5, 0x20)
          @update_pending = false
        end

        # Appends one field to out, a BINARY String.
        #: (String, String, String) -> void
        def field(out, name, value)
          # The table has BINARY Strings, and a BINARY String is unequal
          # to a UTF-8 String with multi-byte characters.
          name = name.b unless name.encoding == Encoding::BINARY || name.ascii_only?
          value = value.b unless value.encoding == Encoding::BINARY || value.ascii_only?
          id = FieldName.id(name)
          name_index = STATIC_INDEX[id]
          index = static_field(name_index, id, value)
          index = dynamic_index(@table.find(name, value)) if index == 0
          if index > 0
            integer(out, index, 7, 0x80)
            return
          end

          encode_literal(out, id, name_index, name, value)
        end

        # Appends field index of block to out, a BINARY String, without
        # slicing Strings on a static or dynamic table hit.
        #: (String, Block, Integer) -> void
        def field_at(out, block, index)
          id = block.name_id(index)
          name_index = STATIC_INDEX[id]
          found = static_field_at(name_index, id, block, index)
          found = dynamic_index(@table.find_in_block(block, index)) if found == 0
          if found > 0
            integer(out, found, 7, 0x80)
            return
          end

          name = id == 0 ? block.name(index) : BINARY_NAMES[id]
          value = block.value(index)
          if id == 0 && FieldName.id(name) != 0
            field(out, name, value)
          else
            encode_literal(out, id, name_index, name, value, true)
          end
        end

        private

        #: (String, Integer, Integer, String, String, ?bool) -> void
        def encode_literal(out, id, name_index, name, value, owned = false)
          name_index = dynamic_index(@table.find_name(name)) if name_index == 0
          if id == FieldName::AUTHORIZATION || id == FieldName::COOKIE || id == FieldName::SET_COOKIE
            literal(out, name, name_index, value, 4, 0x10)
          elsif name.bytesize + value.bytesize + EncoderTable::ENTRY_OVERHEAD > @table.capacity
            literal(out, name, name_index, value, 4, 0x00)
          else
            literal(out, name, name_index, value, 6, 0x40)
            # Block slices are private binary strings. Direct callers retain their strings.
            if owned
              @table.add(name.freeze, value.freeze)
            else
              @table.add(name.b.freeze, value.b.freeze)
            end
          end
        end

        # The static index whose name and value match, or 0. Entries with
        # one name are adjacent in the static table.
        #: (Integer, Integer, String) -> Integer
        def static_field(name_index, id, value)
          return 0 if name_index == 0

          i = name_index - 1
          while i < STATIC_LENGTH && STATIC_NAME_IDS[i] == id
            return i + 1 if STATIC_VALUES[i] == value

            i += 1
          end
          0
        end

        # Same as static_field for field index of block.
        #: (Integer, Integer, Block, Integer) -> Integer
        def static_field_at(name_index, id, block, index)
          return 0 if name_index == 0

          i = name_index - 1
          while i < STATIC_LENGTH && STATIC_NAME_IDS[i] == id
            return i + 1 if block.value_equal?(index, STATIC_VALUES[i])

            i += 1
          end
          0
        end

        #: (String, String, Integer, String, Integer, Integer) -> void
        def literal(out, name, name_index, value, prefix_bits, flags)
          integer(out, name_index, prefix_bits, flags)
          string(out, name) if name_index == 0
          string(out, value)
        end

        #: (Integer) -> Integer
        def dynamic_index(index)
          index == 0 ? 0 : index + STATIC_LENGTH
        end

        # An integer with a prefix of prefix_bits (RFC 7541 5.1).
        #: (String, Integer, Integer, Integer) -> void
        def integer(out, value, prefix_bits, flags)
          mask = (1 << prefix_bits) - 1
          if value < mask
            out << (flags | value)
            return
          end

          out << (flags | mask)
          value -= mask
          while value >= 0x80
            out << ((value & 0x7f) | 0x80)
            value >>= 7
          end
          out << value
        end

        # A string literal (RFC 7541 5.2), in the Huffman form when the
        # Huffman form is no longer than the raw form.
        #: (String, String) -> void
        def string(out, value)
          if @huffman
            size = Huffman.encoded_size(value)
            if size <= value.bytesize
              integer(out, size, 7, 0x80)
              Huffman.encode(value, out)
              return
            end
          end

          integer(out, value.bytesize, 7, 0)
          out.append_as_bytes(value)
        end
      end
    end
  end
end
