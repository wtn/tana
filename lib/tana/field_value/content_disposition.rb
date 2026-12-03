require "tana/error"

module Tana
  module FieldValue
    # A parser for the Content-Disposition field of a multipart/form-data
    # part, as the multipart/form-data encoding algorithm of WHATWG HTML
    # writes it: form-data; name="..."; filename="...". One parser object
    # is reused for each part. The policy entries are in
    # docs/policy/content_disposition.md.
    class ContentDisposition
      MAX_LENGTH = 1024

      FORM_DATA = "form-data".freeze
      NAME = "name".freeze
      FILENAME = "filename".freeze
      EMPTY = "".freeze

      #: () -> void
      def initialize
        @value = EMPTY
        @name_offset = -1
        @name_length = 0
        @filename_offset = -1
        @filename_length = 0
      end

      # Parses a field value.
      #: (String) -> void
      def parse(value)
        @name_offset = -1
        @filename_offset = -1
        @value = value
        stop = value.bytesize
        if stop > MAX_LENGTH
          raise Error.new("CONTENT-DISPOSITION-LENGTH", "Content-Disposition: longer than #{MAX_LENGTH} bytes")
        end

        position = skip_token(value, 0, stop)
        if position == 0
          raise Error.new("CONTENT-DISPOSITION-SYNTAX", "Content-Disposition: expected a disposition type at byte 0")
        end
        unless same?(FORM_DATA, value, 0, position)
          raise Error.new("CONTENT-DISPOSITION-TYPE", "Content-Disposition: the disposition type is not form-data")
        end

        name_offset = -1
        name_length = 0
        filename_offset = -1
        filename_length = 0
        while position < stop
          if value.getbyte(position) != 0x3b
            raise Error.new("CONTENT-DISPOSITION-SYNTAX", "Content-Disposition: expected \";\" at byte #{position}")
          end

          position += 1
          position += 1 while position < stop && (value.getbyte(position) == 0x20 || value.getbyte(position) == 0x09)
          start = position
          position = skip_token(value, position, stop)
          if position == start || position + 1 >= stop || value.getbyte(position) != 0x3d || value.getbyte(position + 1) != 0x22
            raise Error.new("CONTENT-DISPOSITION-SYNTAX", "Content-Disposition: expected a parameter name and =\" at byte #{position}")
          end

          length = position - start
          content = position + 2
          position = skip_quoted(value, content, stop)
          if same?(NAME, value, start, length)
            if name_offset >= 0
              raise Error.new("CONTENT-DISPOSITION-REPEATED", "Content-Disposition: second name parameter at byte #{start}")
            end

            name_offset = content
            name_length = position - content
          elsif same?(FILENAME, value, start, length)
            if filename_offset >= 0
              raise Error.new("CONTENT-DISPOSITION-REPEATED", "Content-Disposition: second filename parameter at byte #{start}")
            end

            filename_offset = content
            filename_length = position - content
          else
            raise Error.new("CONTENT-DISPOSITION-PARAMETER", "Content-Disposition: parameter other than name and filename at byte #{start}")
          end
          position += 1
        end
        raise Error.new("CONTENT-DISPOSITION-NAME", "Content-Disposition: no name parameter") if name_offset < 0

        @name_length = name_length
        @filename_offset = filename_offset
        @filename_length = filename_length
        @name_offset = name_offset
      end

      # The field name, with %0A, %0D and %22 decoded, and "" after a
      # parse that raised.
      #: () -> String
      def name
        return EMPTY if @name_offset < 0

        unescape(@name_offset, @name_length)
      end

      # The file name, with %0A, %0D and %22 decoded, or nil.
      #: () -> String?
      def filename
        return nil if @name_offset < 0 || @filename_offset < 0

        unescape(@filename_offset, @filename_length)
      end

      private

      # The position of the closing quote of a value whose content
      # starts at position. A backslash is a byte of the value.
      #: (String, Integer, Integer) -> Integer
      def skip_quoted(value, position, stop)
        start = position
        while position < stop
          byte = value.getbyte(position)
          break if byte == 0x22
          if (byte < 0x20 && byte != 0x09) || byte == 0x7f
            raise Error.new("CONTENT-DISPOSITION-SYNTAX", "Content-Disposition: control character at byte #{position}")
          end

          position += 1
        end
        if position == stop
          raise Error.new("CONTENT-DISPOSITION-SYNTAX", "Content-Disposition: quoted value with no closing quote")
        end
        unless value.byteslice(start, position - start).force_encoding(Encoding::UTF_8).valid_encoding?
          raise Error.new("CONTENT-DISPOSITION-UTF8", "Content-Disposition: the value at byte #{start} is not UTF-8")
        end

        position
      end

      #: (Integer, Integer) -> String
      def unescape(offset, length)
        stop = offset + length
        position = offset
        position += 1 while position < stop && @value.getbyte(position) != 0x25
        return @value.byteslice(offset, length).force_encoding(Encoding::UTF_8) if position == stop

        out = String.new(encoding: Encoding::BINARY, capacity: length)
        out.bytesplice(0, 0, @value, offset, position - offset)
        while position < stop
          byte = @value.getbyte(position)
          if byte == 0x25 && position + 2 < stop
            escaped = escape(@value.getbyte(position + 1), @value.getbyte(position + 2))
            if escaped >= 0
              out << escaped
              position += 3
              next
            end
          end
          out << byte
          position += 1
        end
        out.force_encoding(Encoding::UTF_8)
      end

      # The byte of %0A, %0D or %22, or -1.
      #: (Integer, Integer) -> Integer
      def escape(high, low)
        if high == 0x30
          return 0x0a if low == 0x41
          return 0x0d if low == 0x44
        elsif high == 0x32 && low == 0x32
          return 0x22
        end
        -1
      end

      #: (String, String, Integer, Integer) -> bool
      def same?(lowercase, value, offset, length)
        return false if lowercase.bytesize != length

        index = 0
        while index < length
          byte = value.getbyte(offset + index)
          byte += 0x20 if byte >= 0x41 && byte <= 0x5a
          return false if byte != lowercase.getbyte(index)

          index += 1
        end
        true
      end

      #: (String, Integer, Integer) -> Integer
      def skip_token(value, position, stop)
        position += 1 while position < stop && tchar?(value.getbyte(position))
        position
      end

      # tchar of RFC 9110 5.6.2.
      #: (Integer) -> bool
      def tchar?(byte)
        return true if (byte >= 0x30 && byte <= 0x39) || (byte >= 0x41 && byte <= 0x5a) || (byte >= 0x61 && byte <= 0x7a)

        byte == 0x21 || (byte >= 0x23 && byte <= 0x27) || byte == 0x2a || byte == 0x2b || byte == 0x2d || byte == 0x2e ||
          byte == 0x5e || byte == 0x5f || byte == 0x60 || byte == 0x7c || byte == 0x7e
      end
    end
  end
end
