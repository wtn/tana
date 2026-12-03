require "tana/error"
require "tana/multipart/sink"

module Tana
  class Multipart
    # A sink for Tana::Multipart that keeps the parts with no filename
    # as text fields in memory. A part with a filename goes to the
    # files sink that the caller supplies, with the same part, data
    # and part_end calls. A part with an empty filename and no data,
    # which a browser sends for a file input with no file, is dropped.
    # The policy entries are in docs/policy/multipart.md.
    class Form < Sink
      MAX_FIELD_BYTES = 262_144
      MAX_BYTES = 1_048_576

      # The number of text fields.
      attr_reader :count #: Integer

      def initialize(files = nil, max_field_bytes = MAX_FIELD_BYTES, max_bytes = MAX_BYTES)
        @files = files
        @max_field_bytes = max_field_bytes
        @max_bytes = max_bytes
        @names = []
        @values = []
        @count = 0
        @bytes = 0
        @file = false
        @unused = false
        @name = "".freeze
        @value = String.new(encoding: Encoding::BINARY)
      end

      # @rbs return: void
      def part(name, filename, content_type)
        @file = !filename.nil?
        @unused = !filename.nil? && filename.empty?
        if @unused
          @name = name
        elsif @file
          if @files.nil?
            raise Error.new("MULTIPART-FILE", "multipart: the part #{name.inspect} has a filename and the form takes no files")
          end

          @files.part(name, filename, content_type)
        else
          @name = name
          @value = String.new(encoding: Encoding::BINARY)
          count_bytes(name.bytesize)
        end
        nil
      end

      # @rbs return: void
      def data(bytes)
        if @unused
          raise Error.new("MULTIPART-FILE-NAME", "multipart: the part #{@name.inspect} has an empty filename and data")
        elsif @file
          @files.data(bytes)
        else
          if @value.bytesize + bytes.bytesize > @max_field_bytes
            raise Error.new("MULTIPART-FIELD-LENGTH", "multipart: the field #{@name.inspect} is longer than #{@max_field_bytes} bytes")
          end

          count_bytes(bytes.bytesize)
          @value.append_as_bytes(bytes)
        end
        nil
      end

      # @rbs return: void
      def part_end
        if @unused
          @unused = false
        elsif @file
          @files.part_end
        else
          value = @value.force_encoding(Encoding::UTF_8)
          unless value.valid_encoding?
            raise Error.new("MULTIPART-FIELD-UTF8", "multipart: the field #{@name.inspect} is not UTF-8")
          end

          @names << @name
          @values << value
          @count += 1
        end
        nil
      end

      # The name of the text field at index, where 0 is the first.
      #: (Integer) -> String
      def name(index)
        raise IndexError, "multipart: no field at index #{index}" if index < 0 || index >= @count

        @names[index]
      end

      #: (Integer) -> String
      def value(index)
        raise IndexError, "multipart: no field at index #{index}" if index < 0 || index >= @count

        @values[index]
      end

      # The value of the first text field with the name, or nil.
      #: (String) -> String?
      def [](name)
        index = 0
        while index < @count
          return @values[index] if @names[index] == name

          index += 1
        end
        nil
      end

      # The values of the text fields with the name, in order.
      #: (String) -> Array[String]
      def values(name)
        out = []
        index = 0
        while index < @count
          out << @values[index] if @names[index] == name
          index += 1
        end
        out
      end

      private

      #: (Integer) -> void
      def count_bytes(length)
        @bytes += length
        return if @bytes <= @max_bytes

        raise Error.new("MULTIPART-FORM-LENGTH", "multipart: the text fields are longer than #{@max_bytes} bytes")
      end
    end
  end
end
