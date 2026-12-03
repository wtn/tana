require "tana/http2/field_name"

module Tana
  module HTTP2
    module HPACK
      # The fields of one header block. Values and unlisted names are byte
      # ranges of one BINARY String. A name from Tana::HTTP2::FieldName is its id,
      # with name offset -1.
      class Block
        ENTRY_OVERHEAD = 32
        EMPTY = "".freeze
        EMPTY_BINARY = "".b.freeze
        STRIDE = 5

        attr_reader :bytes #: String
        attr_reader :count #: Integer
        # The header list size of RFC 9113 6.5.2.
        attr_reader :size #: Integer

        # Takes ownership of storage when the field bytes are already present.
        #: (?Integer, ?String?) -> void
        def initialize(capacity = 0, storage = nil)
          @bytes = storage || (capacity > 0 ? String.new(encoding: Encoding::BINARY, capacity: capacity) : EMPTY_BINARY.dup)
          # Flat stride-5 integer table: [name_id, name_offset, name_length,
          # value_offset, value_length] per entry.
          @entries = []
          @count = 0
          @size = 0
        end

        #: () -> void
        def clear
          @bytes.clear
          @count = 0
          @size = 0
        end

        #: (Integer, Integer, Integer, Integer, Integer) -> void
        def add(name_id, name_offset, name_length, value_offset, value_length)
          base = @count * STRIDE
          @entries[base] = name_id
          @entries[base + 1] = name_offset
          @entries[base + 2] = name_length
          @entries[base + 3] = value_offset
          @entries[base + 4] = value_length
          @count += 1
          @size += name_length + value_length + ENTRY_OVERHEAD
        end

        # Appends a field from Strings.
        #: (String, String) -> void
        def add_strings(name, value)
          id = FieldName.id(name)
          name_offset = -1
          if id == 0
            name_offset = @bytes.bytesize
            @bytes.append_as_bytes(name)
          end
          value_offset = @bytes.bytesize
          @bytes.append_as_bytes(value)
          add(id, name_offset, name.bytesize, value_offset, value.bytesize)
        end

        # Appends a field with a known FieldName id (> 0) and String value.
        #: (Integer, String) -> void
        def add_known(id, value)
          value_offset = @bytes.bytesize
          @bytes.append_as_bytes(value) unless value.empty?
          add(id, -1, FieldName::NAMES[id].bytesize, value_offset, value.bytesize)
        end

        # Appends a field whose name (when id == 0) and value are byte
        # ranges in src, lowercasing an unknown name in place without
        # allocating intermediate Strings.
        #: (Integer, String, Integer, Integer, Integer, Integer) -> void
        def add_slice(id, src, name_offset, name_length, value_offset, value_length)
          stored_name_offset = -1
          if id == 0
            stored_name_offset = @bytes.bytesize
            @bytes.bytesplice(stored_name_offset, 0, src, name_offset, name_length)
            i = 0
            while i < name_length
              byte = @bytes.getbyte(stored_name_offset + i)
              @bytes.setbyte(stored_name_offset + i, byte + 0x20) if byte >= 0x41 && byte <= 0x5a
              i += 1
            end
          end
          stored_value_offset = @bytes.bytesize
          @bytes.bytesplice(stored_value_offset, 0, src, value_offset, value_length) if value_length > 0
          add(id, stored_name_offset, name_length, stored_value_offset, value_length)
        end

        # Appends a field whose name (when id == 0) and value are already
        # in bytes, lowercasing an unknown name in place.
        #: (Integer, Integer, Integer, Integer, Integer) -> void
        def add_stored(id, name_offset, name_length, value_offset, value_length)
          return add(id, -1, name_length, value_offset, value_length) if id > 0

          i = name_offset
          stop = name_offset + name_length
          while i < stop
            byte = @bytes.getbyte(i)
            @bytes.setbyte(i, byte + 0x20) if byte >= 0x41 && byte <= 0x5a
            i += 1
          end
          add(0, name_offset, name_length, value_offset, value_length)
        end

        # Removes the fields from position count on, and the bytes from
        # bytesize on.
        #: (Integer, Integer) -> void
        def truncate(count, bytesize)
          while @count > count
            @count -= 1
            base = @count * STRIDE
            @size -= @entries[base + 2] + @entries[base + 4] + ENTRY_OVERHEAD
          end
          @bytes.bytesplice(bytesize, @bytes.bytesize - bytesize, EMPTY) if bytesize < @bytes.bytesize
        end

        # Removes the field at index. The bytes of the field stay in bytes.
        #: (Integer) -> void
        def remove(index)
          base = index * STRIDE
          @size -= @entries[base + 2] + @entries[base + 4] + ENTRY_OVERHEAD
          @count -= 1
          stop = @count * STRIDE
          while base < stop
            @entries[base] = @entries[base + STRIDE]
            @entries[base + 1] = @entries[base + STRIDE + 1]
            @entries[base + 2] = @entries[base + STRIDE + 2]
            @entries[base + 3] = @entries[base + STRIDE + 3]
            @entries[base + 4] = @entries[base + STRIDE + 4]
            base += STRIDE
          end
        end

        #: (Integer) -> Integer
        def name_id(index)
          @entries[index * STRIDE]
        end

        #: (Integer, Integer) -> Integer
        def find_id(id, index)
          while index < @count
            return index if @entries[index * STRIDE] == id

            index += 1
          end
          -1
        end

        #: (Integer) -> Integer
        def name_offset(index)
          @entries[(index * STRIDE) + 1]
        end

        #: (Integer) -> Integer
        def name_length(index)
          @entries[(index * STRIDE) + 2]
        end

        #: (Integer) -> Integer
        def value_offset(index)
          @entries[(index * STRIDE) + 3]
        end

        #: (Integer) -> Integer
        def value_length(index)
          @entries[(index * STRIDE) + 4]
        end

        # A name from Tana::HTTP2::FieldName is the frozen table String. Another
        # name is a new BINARY String.
        #: (Integer) -> String
        def name(index)
          base = index * STRIDE
          id = @entries[base]
          return FieldName::NAMES[id] if id > 0

          @bytes.byteslice(@entries[base + 1], @entries[base + 2])
        end

        # A new BINARY String.
        #: (Integer) -> String
        def value(index)
          base = index * STRIDE
          @bytes.byteslice(@entries[base + 3], @entries[base + 4])
        end

        #: (Integer, String) -> bool
        def name_equal?(index, name)
          base = index * STRIDE
          length = @entries[base + 2]
          return false if length != name.bytesize

          id = @entries[base]
          return FieldName::NAMES[id] == name if id > 0

          offset = @entries[base + 1]
          i = 0
          while i < length
            return false if @bytes.getbyte(offset + i) != name.getbyte(i)

            i += 1
          end
          true
        end

        #: (Integer, String) -> bool
        def value_equal?(index, value)
          base = index * STRIDE
          length = @entries[base + 4]
          return false if length != value.bytesize

          offset = @entries[base + 3]
          i = 0
          while i < length
            return false if @bytes.getbyte(offset + i) != value.getbyte(i)

            i += 1
          end
          true
        end
      end
    end
  end
end
