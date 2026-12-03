require "tana/error"
require "tana/http2/field_name"
require "tana/http2/hpack/block"
require "tana/http2/hpack/decoder_table"
require "tana/http2/hpack/huffman"
require "tana/http2/hpack/static"

module Tana
  module HTTP2
    module HPACK
      # Decodes the header blocks of one connection into Tana::HTTP2::HPACK::Block
      # objects. After a Tana::Error other than HPACK-LIST-SIZE the dynamic
      # table no longer matches the table of the peer, and the connection
      # ends with COMPRESSION_ERROR.
      class Decoder
        MAX_SIZE_UPDATES = 2
        MAX_INTEGER = 0xffffffff

        attr_reader :table #: DecoderTable

        # max_table_size is SETTINGS_HEADER_TABLE_SIZE as this side
        # advertises it. max_header_list_size is
        # SETTINGS_MAX_HEADER_LIST_SIZE.
        #: (?max_table_size: Integer, ?max_header_list_size: Integer) -> void
        def initialize(max_table_size: 4096, max_header_list_size: 65_536)
          @limit = max_table_size
          @max_header_list_size = max_header_list_size
          @table = DecoderTable.new(max_table_size)
          @update_required = false
          @input = Block::EMPTY
          @position = 0
          @stop = 0
          @name_id = 0
          @name_offset = 0
          @name_length = 0
        end

        # Call when the peer acknowledges a new SETTINGS_HEADER_TABLE_SIZE.
        # After a size below the current size of the table, the next
        # header block has to start with a dynamic table size update
        # (RFC 9113 4.3.1).
        #: (Integer) -> void
        def max_table_size=(size)
          @limit = size
          if size < @table.size
            @update_required = true
          elsif size < @table.capacity
            @table.capacity = size
          end
        end

        # Decodes input[offset, length], a BINARY String, and appends the
        # fields to block. Returns the count of fields in the header block.
        # On HPACK-LIST-SIZE the whole header block has been read, so the
        # dynamic table matches the table of the peer, and block has the
        # fields before the limit.
        #: (String, Integer, Integer, Block) -> Integer
        def decode(input, offset, length, block)
          @input = input
          @position = offset
          @stop = offset + length
          bytes = block.bytes
          fields = 0
          updates = 0
          over = false
          copied_over = 0
          hard_copy_limit = @max_header_list_size * 2
          while @position < @stop
            byte = input.getbyte(@position)
            if byte >= 0x20 && byte < 0x40
              raise Error.new("HPACK-UPDATE-POSITION", "dynamic table size update after a header field (RFC 7541 4.2)") if fields > 0

              updates += 1
              if updates > MAX_SIZE_UPDATES
                raise Error.new("HPACK-UPDATE-COUNT", "more than #{MAX_SIZE_UPDATES} dynamic table size updates in a header block")
              end

              size = integer(5)
              if size > @limit
                raise Error.new("HPACK-UPDATE-LIMIT", "dynamic table size update #{size} is above the limit #{@limit} (RFC 7541 6.3)")
              end

              @table.capacity = size
              @update_required = false
              next
            end

            if @update_required
              raise Error.new("HPACK-UPDATE-MISSING", "header block without a dynamic table size update after a lowered SETTINGS_HEADER_TABLE_SIZE (RFC 9113 4.3.1)")
            end
            count = block.count
            mark = bytes.bytesize
            if byte >= 0x80
              index = integer(7)
              raise Error.new("HPACK-INDEX-ZERO", "index 0 in an indexed header field (RFC 7541 6.1)") if index == 0

              check_index(index)
              indexed(index, block) unless over
            elsif byte >= 0x40
              literal(6, block)
              @table.add(block, count)
              if over
                copied_over += block.name_length(count) + block.value_length(count) + Block::ENTRY_OVERHEAD
              end
            elsif over
              skip_literal(4, bytes)
            else
              literal(4, block)
            end
            fields += 1
            over = true if block.size > @max_header_list_size
            if over
              block.truncate(count, mark)
              if copied_over > hard_copy_limit
                @input = Block::EMPTY
                raise Error.new("HPACK-LIST-OVERFLOW", "header block exceeds decompression copy limit")
              end
            end
          end
          @input = Block::EMPTY
          if over
            raise Error.new("HPACK-LIST-SIZE", "header list size is above #{@max_header_list_size} (RFC 9113 6.5.2)")
          end

          fields
        end

        private

        # An integer with a prefix of prefix_bits (RFC 7541 5.1).
        #: (Integer) -> Integer
        def integer(prefix_bits)
          raise Error.new("HPACK-INTEGER-TRUNCATED", "header block ends inside an integer (RFC 7541 5.1)") if @position >= @stop

          mask = (1 << prefix_bits) - 1
          value = @input.getbyte(@position) & mask
          @position += 1
          return value if value < mask

          shift = 0
          while true
            raise Error.new("HPACK-INTEGER-TRUNCATED", "header block ends inside an integer (RFC 7541 5.1)") if @position >= @stop

            byte = @input.getbyte(@position)
            @position += 1
            value += (byte & 0x7f) << shift
            break if byte < 0x80

            shift += 7
            raise Error.new("HPACK-INTEGER-LENGTH", "integer has more than 5 continuation bytes (RFC 7541 5.1)") if shift > 28
          end
          raise Error.new("HPACK-INTEGER-RANGE", "integer #{value} is above 2**32-1 (RFC 7541 5.1)") if value > MAX_INTEGER

          value
        end

        # Appends a string literal (RFC 7541 5.2) to out.
        #: (String) -> void
        def string(out)
          raise Error.new("HPACK-INTEGER-TRUNCATED", "header block ends inside an integer (RFC 7541 5.1)") if @position >= @stop

          huffman = @input.getbyte(@position) >= 0x80
          length = integer(7)
          if length > @stop - @position
            raise Error.new("HPACK-STRING-LENGTH", "string length #{length} passes the end of the header block (RFC 7541 5.2)")
          end

          if huffman
            Huffman.decode(@input, @position, length, out)
          else
            out.bytesplice(out.bytesize, 0, @input, @position, length)
          end
          @position += length
        end

        # An indexed header field (RFC 7541 6.1).
        #: (Integer, Block) -> void
        def indexed(index, block)
          bytes = block.bytes
          name_at(index, bytes)
          value_offset = bytes.bytesize
          if index <= STATIC_LENGTH
            bytes.append_as_bytes(STATIC_VALUES[index - 1])
          else
            @table.copy_value(index - STATIC_LENGTH, bytes)
          end
          block.add(@name_id, @name_offset, @name_length, value_offset, bytes.bytesize - value_offset)
        end

        # A literal header field (RFC 7541 6.2) with an index prefix of
        # prefix_bits.
        #: (Integer, Block) -> void
        def literal(prefix_bits, block)
          bytes = block.bytes
          index = integer(prefix_bits)
          if index == 0
            start = bytes.bytesize
            string(bytes)
            @name_length = bytes.bytesize - start
            @name_id = FieldName.lookup(bytes, start, @name_length)
            @name_offset = @name_id > 0 ? -1 : start
          else
            check_index(index)
            name_at(index, bytes)
          end
          value_offset = bytes.bytesize
          string(bytes)
          block.add(@name_id, @name_offset, @name_length, value_offset, bytes.bytesize - value_offset)
        end

        # Validates a non-indexed literal after the header list size limit
        # without copying dynamic table names into block.
        #: (Integer, String) -> void
        def skip_literal(prefix_bits, scratch)
          index = integer(prefix_bits)
          mark = scratch.bytesize
          if index == 0
            string(scratch)
            scratch.bytesplice(mark, scratch.bytesize - mark, Block::EMPTY) if scratch.bytesize > mark
          else
            check_index(index)
          end
          string(scratch)
          scratch.bytesplice(mark, scratch.bytesize - mark, Block::EMPTY) if scratch.bytesize > mark
        end

        # Sets @name_id, @name_offset and @name_length to the name at
        # index, and appends a name with id 0 to bytes.
        #: (Integer, String) -> void
        def name_at(index, bytes)
          if index <= STATIC_LENGTH
            @name_id = STATIC_NAME_IDS[index - 1]
            @name_offset = -1
            @name_length = STATIC_NAMES[index - 1].bytesize
            return
          end

          entry = index - STATIC_LENGTH
          @name_id = @table.name_id(entry)
          @name_length = @table.name_length(entry)
          if @name_id > 0
            @name_offset = -1
          else
            @name_offset = bytes.bytesize
            @table.copy_name(entry, bytes)
          end
        end

        #: (Integer) -> void
        def check_index(index)
          return if index - STATIC_LENGTH <= @table.length

          raise Error.new("HPACK-INDEX-RANGE", "index #{index} is past the static and dynamic tables (RFC 7541 2.3.3)")
        end
      end
    end
  end
end
