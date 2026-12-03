require "tana/fields"
require "tana/transport"

module Tana
  # The body of a request, read in chunks from a transport.
  class Body
    # The value of content-length, or -1 when the request has none.
    attr_reader :length #: Integer

    # transport has read, which returns the next chunk as a BINARY
    # String or nil after the last chunk, and trailers, which returns
    # the trailer fields or nil.
    #: (Transport, Integer) -> void
    def initialize(transport, length)
      @transport = transport
      @length = length
      @ended = false
    end

    # The next chunk, or nil at the end of the body. Waits for the
    # chunk.
    #: () -> String?
    def read
      return nil if @ended

      chunk = @transport.read
      @ended = true if chunk.nil?
      chunk
    end

    # The remainder of the body as one BINARY String.
    #: () -> String
    def read_all
      whole = String.new(encoding: Encoding::BINARY)
      while (chunk = read)
        whole.append_as_bytes(chunk)
      end
      whole
    end

    #: () { (String) -> void } -> void
    def each
      while (chunk = read)
        yield chunk
      end
    end

    # True after read returned nil.
    #: () -> bool
    def ended?
      @ended
    end

    # The trailer fields, or nil. Present after the end of the body.
    #: () -> Fields?
    def trailers
      @ended ? @transport.trailers : nil
    end
  end
end
