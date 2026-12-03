module Tana
  module HTTP2
    module HPACK
      # The dynamic table of RFC 7541 2.3.2 and 4 on the encoding side.
      # Index 1 is the newest entry. Names and values are BINARY Strings.
      class EncoderTable
        ENTRY_OVERHEAD = 32

        attr_reader :capacity #: Integer
        attr_reader :size #: Integer

        #: (Integer) -> void
        def initialize(capacity)
          @capacity = capacity
          @size = 0
          # Oldest first, so eviction is a shift and insertion a push.
          @names = []
          @values = []
          @tags = []
        end

        #: () -> Integer
        def length
          @names.length
        end

        #: (Integer) -> String
        def name(index)
          @names[@names.length - index]
        end

        #: (Integer) -> String
        def value(index)
          @values[@values.length - index]
        end

        #: (Integer) -> void
        def capacity=(capacity)
          @capacity = capacity
          evict(0)
        end

        #: (String, String) -> void
        def add(name, value)
          entry = name.bytesize + value.bytesize + ENTRY_OVERHEAD
          evict(entry)
          return if entry > @capacity

          @names << name
          @values << value
          @tags << tag(value, 0, value.bytesize)
          @size += entry
        end

        # Index of the newest entry equal to name and value, or 0.
        #: (String, String) -> Integer
        def find(name, value)
          match = @values.rindex(value)
          return 0 unless match

          i = Integer(match)
          while i >= 0
            return @names.length - i if @values[i] == value && @names[i] == name

            i -= 1
          end
          0
        end

        # Index of the newest entry equal to field index of block, or 0.
        #: (Block, Integer) -> Integer
        def find_in_block(block, index)
          i = @names.length - 1
          if i >= 4
            key = tag(block.bytes, block.value_offset(index), block.value_length(index))
            match = @tags.rindex(key)
            return 0 unless match

            i = Integer(match)
          end
          while i >= 0
            return @names.length - i if block.value_equal?(index, @values[i]) && block.name_equal?(index, @names[i])

            i -= 1
            if key
              i -= 1 while i >= 0 && @tags[i] != key
            end
          end
          0
        end

        # Index of the newest entry named name, or 0.
        #: (String) -> Integer
        def find_name(name)
          match = @names.rindex(name)
          match ? @names.length - Integer(match) : 0
        end

        private

        # Sample both ends for values with a shared prefix or suffix.
        # A tag only selects a candidate for the full comparison.
        #: (String, Integer, Integer) -> Integer
        def tag(bytes, offset, length)
          return 0 if length == 0

          last = offset + length - 1
          key = (length << 16) | bytes.getbyte(last)
          key |= bytes.getbyte(last - 1) << 8 if length > 1
          return key if length < 5

          (key << 16) | (bytes.getbyte(offset + 1) << 8) | bytes.getbyte(offset + 2)
        end

        #: (Integer) -> void
        def evict(incoming)
          while @names.length > 0 && @size + incoming > @capacity
            name = @names.shift
            value = @values.shift
            @tags.shift
            @size -= name.bytesize + value.bytesize + ENTRY_OVERHEAD
          end
        end
      end
    end
  end
end
