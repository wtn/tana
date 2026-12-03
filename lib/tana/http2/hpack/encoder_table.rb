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
          @size += entry
        end

        # Index of the newest entry equal to name and value, or 0.
        #: (String, String) -> Integer
        def find(name, value)
          i = @names.length - 1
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
          while i >= 0
            return @names.length - i if block.value_equal?(index, @values[i]) && block.name_equal?(index, @names[i])

            i -= 1
          end
          0
        end

        # Index of the newest entry named name, or 0.
        #: (String) -> Integer
        def find_name(name)
          i = @names.length - 1
          while i >= 0
            return @names.length - i if @names[i] == name

            i -= 1
          end
          0
        end

        private

        #: (Integer) -> void
        def evict(incoming)
          while @names.length > 0 && @size + incoming > @capacity
            name = @names.shift
            value = @values.shift
            @size -= name.bytesize + value.bytesize + ENTRY_OVERHEAD
          end
        end
      end
    end
  end
end
