require "tana/http2/field_name"
require "tana/http2/hpack/block"

module Tana
  module HTTP2
    module HPACK
      # The dynamic table of RFC 7541 2.3.2 and 4 on the decoding side.
      # Index 1 is the newest entry. Entries are byte ranges of one BINARY
      # String, oldest first, and a name from Tana::HTTP2::FieldName is its id,
      # with name offset -1. The arrays have the evicted entries before
      # position @head until compact removes them.
      class DecoderTable
        COMPACT_AT = 4096
        COMPACT_ENTRIES = 256

        attr_reader :capacity #: Integer
        attr_reader :size #: Integer

        #: (Integer) -> void
        def initialize(capacity)
          @capacity = capacity
          @size = 0
          @bytes = String.new(encoding: Encoding::BINARY, capacity: 1024)
          @name_ids = []
          @name_offsets = []
          @name_lengths = []
          @value_offsets = []
          @value_lengths = []
          @head = 0
        end

        #: () -> Integer
        def length
          @name_ids.length - @head
        end

        #: (Integer) -> void
        def capacity=(capacity)
          @capacity = capacity
          evict(0)
        end

        # Adds field index of block as the newest entry.
        #: (Block, Integer) -> void
        def add(block, index)
          name_length = block.name_length(index)
          value_length = block.value_length(index)
          entry = name_length + value_length + Block::ENTRY_OVERHEAD
          evict(entry)
          return if entry > @capacity

          id = block.name_id(index)
          name_offset = -1
          if id == 0
            name_offset = @bytes.bytesize
            @bytes.bytesplice(name_offset, 0, block.bytes, block.name_offset(index), name_length)
          end
          value_offset = @bytes.bytesize
          @bytes.bytesplice(value_offset, 0, block.bytes, block.value_offset(index), value_length)
          @name_ids << id
          @name_offsets << name_offset
          @name_lengths << name_length
          @value_offsets << value_offset
          @value_lengths << value_length
          @size += entry
        end

        #: (Integer) -> Integer
        def name_id(index)
          @name_ids[@name_ids.length - index]
        end

        #: (Integer) -> Integer
        def name_length(index)
          @name_lengths[@name_ids.length - index]
        end

        #: (Integer) -> Integer
        def value_length(index)
          @value_lengths[@name_ids.length - index]
        end

        # Appends the name of an entry with name id 0 to out, a BINARY String.
        #: (Integer, String) -> void
        def copy_name(index, out)
          position = @name_ids.length - index
          out.bytesplice(out.bytesize, 0, @bytes, @name_offsets[position], @name_lengths[position])
        end

        # An unlisted key and its value occupy one contiguous range.
        #: (Integer, Block) -> void
        def copy_field(index, block)
          position = @name_ids.length - index
          id = @name_ids[position]
          length = @name_lengths[position]
          value_length = @value_lengths[position]
          prefix = id == 0 ? length : 0
          out = block.bytes
          offset = out.bytesize
          out.bytesplice(offset, 0, @bytes, @value_offsets[position] - prefix, prefix + value_length)
          block.add(id, id == 0 ? offset : -1, length, offset + prefix, value_length)
        end

        # Appends the value of an entry to out, a BINARY String.
        #: (Integer, String) -> void
        def copy_value(index, out)
          position = @name_ids.length - index
          out.bytesplice(out.bytesize, 0, @bytes, @value_offsets[position], @value_lengths[position])
        end

        #: (Integer) -> String
        def name(index)
          position = @name_ids.length - index
          id = @name_ids[position]
          return FieldName::NAMES[id] if id > 0

          @bytes.byteslice(@name_offsets[position], @name_lengths[position])
        end

        #: (Integer) -> String
        def value(index)
          position = @name_ids.length - index
          @bytes.byteslice(@value_offsets[position], @value_lengths[position])
        end

        private

        #: (Integer) -> void
        def evict(incoming)
          while @head < @name_ids.length && @size + incoming > @capacity
            @size -= @name_lengths[@head] + @value_lengths[@head] + Block::ENTRY_OVERHEAD
            @head += 1
          end
          compact
        end

        # Drops the evicted entries from the arrays and their bytes from
        # the front of @bytes.
        #: () -> void
        def compact
          count = @name_ids.length - @head
          if count == 0
            @name_ids.clear
            @name_offsets.clear
            @name_lengths.clear
            @value_offsets.clear
            @value_lengths.clear
            @bytes.clear
            @head = 0
            return
          end
          dead = @name_offsets[@head] < 0 ? @value_offsets[@head] : @name_offsets[@head]
          return if dead < COMPACT_AT && @head < COMPACT_ENTRIES

          @bytes.bytesplice(0, dead, Block::EMPTY)
          i = 0
          while i < count
            from = @head + i
            @name_ids[i] = @name_ids[from]
            @name_offsets[i] = @name_offsets[from] < 0 ? -1 : @name_offsets[from] - dead
            @name_lengths[i] = @name_lengths[from]
            @value_offsets[i] = @value_offsets[from] - dead
            @value_lengths[i] = @value_lengths[from]
            i += 1
          end
          while @name_ids.length > count
            @name_ids.pop
            @name_offsets.pop
            @name_lengths.pop
            @value_offsets.pop
            @value_lengths.pop
          end
          @head = 0
        end
      end
    end
  end
end
