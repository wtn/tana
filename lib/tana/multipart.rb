require "tana/error"
require "tana/field_value/content_disposition"
require "tana/field_value/content_type"
require "tana/multipart/sink"

module Tana
  # An incremental parser for a multipart/form-data body, as the
  # multipart/form-data encoding algorithm of WHATWG HTML writes it. The
  # caller feeds chunks, and the parser calls the sink, a subclass of
  # Tana::Multipart::Sink:
  #
  #   sink.part(name, filename, content_type)  # String, String?, String?
  #   sink.data(bytes)                         # a BINARY String
  #   sink.part_end
  #
  # The policy entries are in docs/policy/multipart.md.
  class Multipart
    MAX_PARTS = 4096
    MAX_HEADER_BYTES = 4096
    MAX_BOUNDARY_LENGTH = 70

    START = 0
    AFTER_BOUNDARY = 1
    HEADERS = 2
    DATA = 3
    CLOSED = 4
    FAILED = 5

    EMPTY = "".b.freeze
    CRLF = "\r\n".b.freeze
    DISPOSITION = "content-disposition".freeze
    TYPE = "content-type".freeze
    ENCODING = "content-transfer-encoding".freeze

    # The number of parts begun so far.
    attr_reader :parts #: Integer

    #: (String, Sink) -> void
    def initialize(boundary, sink)
      check_boundary(boundary)
      @sink = sink
      @first = String.new(encoding: Encoding::BINARY)
      @first << "--" << boundary
      @delimiter = String.new(encoding: Encoding::BINARY)
      @delimiter << "\r\n--" << boundary
      @buffer = String.new(encoding: Encoding::BINARY)
      @state = START
      @parts = 0
      @header_bytes = 0
      @trailer = 0
      @disposition = FieldValue::ContentDisposition.new
      @content_type = FieldValue::ContentType.new
      @has_disposition = false
      @type = nil
    end

    # Whether the closing delimiter was read.
    #: () -> bool
    def closed?
      @state == CLOSED
    end

    # Parses the next bytes of the body.
    # @rbs return: void
    def feed(chunk)
      raise Error.new("MULTIPART-STATE", "multipart: feed after an error") if @state == FAILED

      @buffer.append_as_bytes(chunk)
      begin
        position = 0
        while true
          before = position
          state = @state
          position = step(position)
          break if position == before && state == @state
        end
        @buffer.bytesplice(0, position, EMPTY) if position > 0
      rescue Error
        @state = FAILED
        raise
      end
    end

    # Checks that the body ended after the closing delimiter.
    # @rbs return: void
    def finish
      return if @state == CLOSED && @trailer != 1

      failed = @state == FAILED
      @state = FAILED
      raise Error.new("MULTIPART-STATE", "multipart: finish after an error") if failed

      raise Error.new("MULTIPART-TRUNCATED", "multipart: the body ends before the closing delimiter")
    end

    private

    # Consumes what the buffer allows from position in the current
    # state. Returns the new position.
    #: (Integer) -> Integer
    def step(position)
      available = @buffer.bytesize - position
      if @state == DATA
        data(position)
      elsif @state == HEADERS
        header_line(position)
      elsif @state == AFTER_BOUNDARY
        return position if available < 2

        after_boundary(position)
      elsif @state == START
        return position if available < @first.bytesize

        unless starts?(@first, position)
          raise Error.new("MULTIPART-PREAMBLE", "multipart: the body does not start with the boundary delimiter")
        end

        @state = AFTER_BOUNDARY
        position + @first.bytesize
      else
        trailer(position)
      end
    end

    #: (Integer) -> Integer
    def after_boundary(position)
      first = @buffer.getbyte(position)
      second = @buffer.getbyte(position + 1)
      if first == 0x0d && second == 0x0a
        raise Error.new("MULTIPART-PARTS", "multipart: more than #{MAX_PARTS} parts") if @parts == MAX_PARTS

        @parts += 1
        @header_bytes = 0
        @has_disposition = false
        @type = nil
        @state = HEADERS
      elsif first == 0x2d && second == 0x2d
        @state = CLOSED
      else
        raise Error.new("MULTIPART-BOUNDARY", "multipart: expected CRLF or \"--\" after the boundary")
      end
      position + 2
    end

    #: (Integer) -> Integer
    def header_line(position)
      line_end = @buffer.byteindex(CRLF, position)
      length = (line_end.nil? ? @buffer.bytesize : line_end + 2) - position
      if @header_bytes + length > MAX_HEADER_BYTES
        raise Error.new("MULTIPART-HEADERS", "multipart: part headers longer than #{MAX_HEADER_BYTES} bytes")
      end
      return position if line_end.nil?

      @header_bytes += length
      if line_end == position
        raise Error.new("MULTIPART-DISPOSITION", "multipart: a part has no Content-Disposition header") unless @has_disposition

        @sink.part(@disposition.name, @disposition.filename, @type)
        @state = DATA
        return position + 2
      end

      header(position, line_end)
      line_end + 2
    end

    # Parses the header line between position and stop.
    #: (Integer, Integer) -> void
    def header(position, stop)
      first = @buffer.getbyte(position)
      if first == 0x20 || first == 0x09
        raise Error.new("MULTIPART-HEADER-FOLD", "multipart: folded part header")
      end

      colon = position
      colon += 1 while colon < stop && tchar?(@buffer.getbyte(colon))
      if colon == position || colon == stop || @buffer.getbyte(colon) != 0x3a
        raise Error.new("MULTIPART-HEADER", "multipart: expected a header name and \":\"")
      end

      start = colon + 1
      start += 1 while start < stop && blank?(@buffer.getbyte(start))
      last = stop
      last -= 1 while last > start && blank?(@buffer.getbyte(last - 1))
      index = start
      while index < last
        byte = @buffer.getbyte(index)
        if (byte < 0x20 && byte != 0x09) || byte == 0x7f
          raise Error.new("MULTIPART-HEADER", "multipart: control character in a part header")
        end

        index += 1
      end
      length = colon - position
      if name?(DISPOSITION, position, length)
        raise Error.new("MULTIPART-HEADER-REPEATED", "multipart: second Content-Disposition header") if @has_disposition

        @disposition.parse(@buffer.byteslice(start, last - start))
        @has_disposition = true
      elsif name?(TYPE, position, length)
        raise Error.new("MULTIPART-HEADER-REPEATED", "multipart: second Content-Type header") unless @type.nil?

        type = @buffer.byteslice(start, last - start)
        @content_type.parse(type)
        @type = type
      elsif name?(ENCODING, position, length)
        raise Error.new("MULTIPART-TRANSFER-ENCODING", "multipart: Content-Transfer-Encoding header")
      end
    end

    #: (Integer) -> Integer
    def data(position)
      found = @buffer.byteindex(@delimiter, position)
      if found.nil?
        # The tail may be the start of a delimiter.
        keep = @delimiter.bytesize - 1
        stop = @buffer.bytesize - keep
        return position if stop <= position

        @sink.data(@buffer.byteslice(position, stop - position))
        return stop
      end

      @sink.data(@buffer.byteslice(position, found - position)) if found > position
      @sink.part_end
      @state = AFTER_BOUNDARY
      found + @delimiter.bytesize
    end

    # After the closing delimiter: CRLF or nothing.
    #: (Integer) -> Integer
    def trailer(position)
      stop = @buffer.bytesize
      while position < stop
        byte = @buffer.getbyte(position)
        if @trailer >= 2 || byte != (@trailer == 0 ? 0x0d : 0x0a)
          raise Error.new("MULTIPART-EPILOGUE", "multipart: bytes after the closing delimiter")
        end

        @trailer += 1
        position += 1
      end
      position
    end

    #: (String, Integer) -> bool
    def starts?(bytes, position)
      return false if @buffer.bytesize - position < bytes.bytesize

      index = 0
      while index < bytes.bytesize
        return false if @buffer.getbyte(position + index) != bytes.getbyte(index)

        index += 1
      end
      true
    end

    #: (String, Integer, Integer) -> bool
    def name?(lowercase, offset, length)
      return false if lowercase.bytesize != length

      index = 0
      while index < length
        byte = @buffer.getbyte(offset + index)
        byte += 0x20 if byte >= 0x41 && byte <= 0x5a
        return false if byte != lowercase.getbyte(index)

        index += 1
      end
      true
    end

    # boundary of RFC 2046 5.1.1: 1 to 70 bchars, the last not a space.
    #: (String) -> void
    def check_boundary(boundary)
      length = boundary.bytesize
      if length == 0 || length > MAX_BOUNDARY_LENGTH || boundary.getbyte(length - 1) == 0x20
        raise Error.new("MULTIPART-BOUNDARY-PARAMETER", "multipart: the boundary is not 1 to 70 characters with no space at the end")
      end

      index = 0
      while index < length
        unless bchar?(boundary.getbyte(index))
          raise Error.new("MULTIPART-BOUNDARY-PARAMETER", "multipart: the boundary has a byte outside bchars at byte #{index}")
        end

        index += 1
      end
    end

    #: (Integer) -> bool
    def bchar?(byte)
      return true if (byte >= 0x30 && byte <= 0x39) || (byte >= 0x41 && byte <= 0x5a) || (byte >= 0x61 && byte <= 0x7a)

      byte == 0x27 || byte == 0x28 || byte == 0x29 || byte == 0x2b || byte == 0x5f || byte == 0x2c || byte == 0x2d ||
        byte == 0x2e || byte == 0x2f || byte == 0x3a || byte == 0x3d || byte == 0x3f || byte == 0x20
    end

    #: (Integer) -> bool
    def blank?(byte)
      byte == 0x20 || byte == 0x09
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
