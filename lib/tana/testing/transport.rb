require "tana/body"
require "tana/error"
require "tana/fields"
require "tana/http2/hpack/block"
require "tana/request"
require "tana/response"
require "tana/transport"

module Tana
  module Testing
    # A transport in memory, for a test of an app with no socket. It
    # supplies the request body from an Array of chunks and records
    # what the response sent.
    class Transport < Tana::Transport
      # The status of the final response head, or 0.
      attr_reader :status #: Integer
      # The fields of the final response head, as [name, value] pairs.
      attr_reader :fields #: Array[Array[String]]
      # The informational heads, as [status, pairs].
      attr_reader :informational #: Array[untyped]
      # The body bytes.
      attr_reader :body #: String
      # The size of each send_data call with bytes.
      attr_reader :writes #: Array[Integer]
      # The trailer fields as pairs, or nil.
      attr_reader :trailers_sent #: Array[Array[String]]?
      attr_writer :request_trailers #: Fields?

      #: (?Array[String]) -> void
      def initialize(chunks = [])
        @chunks = chunks
        @next_chunk = 0
        @request_trailers = nil
        @status = 0
        @fields = []
        @informational = []
        @body = String.new(encoding: Encoding::BINARY)
        @writes = []
        @trailers_sent = nil
        @ended = false
        @cancelled = false
        @stall_index = -1
        @stalls = 0
        @waits = []
        @woken = false
        @window = 1_073_741_824
        @reset_code = -1
      end

      # True after the response ended.
      #: () -> bool
      def ended?
        @ended
      end

      # The value of a field of the final response head, or nil.
      #: (String) -> String?
      def [](name)
        pair = @fields.find { |field| field[0] == name }
        pair && pair[1]
      end

      # Makes the peer give up: cancelled? is true, and a later send
      # raises.
      #: () -> void
      def cancel
        @cancelled = true
      end

      #: () -> bool
      def cancelled?
        @cancelled
      end

      #: () -> String?
      def read
        raise Error.new("STREAM-CANCELLED", "the peer cancelled the request") if @cancelled
        return nil if @next_chunk >= @chunks.length

        chunk = @chunks[@next_chunk]
        @next_chunk += 1
        chunk.b
      end

      # Makes wait return false the next count times that the chunk at
      # index is the next chunk, as a peer that is silent does.
      #: (Integer, Integer) -> void
      def stall(index, count)
        @stall_index = index
        @stalls = count
      end

      # The seconds of each wait call that returned 0.
      attr_reader :waits #: Array[Float]

      # The send window for send_some, in bytes. send_data does not
      # look at it.
      attr_accessor :window #: Integer

      # The error code of a reset, or -1.
      attr_reader :reset_code #: Integer

      # 1 for a chunk or the end, 2 after a wake, 0 for a stall.
      #: (Float) -> Integer
      def wait(seconds)
        raise Error.new("STREAM-CANCELLED", "the peer cancelled the request") if @cancelled

        if @woken
          @woken = false
          return 2
        end
        return 1 if @stalls == 0 || @next_chunk != @stall_index

        @stalls -= 1
        @waits << seconds
        0
      end

      #: () -> void
      def wake
        @woken = true
      end

      # Takes the bytes from offset that the window allows.
      #: (String, Integer) -> Integer
      def send_some(bytes, offset)
        check
        count = bytes.bytesize - offset
        count = @window if count > @window
        @window -= count
        @body.append_as_bytes(bytes.byteslice(offset, count))
        @writes << count if count > 0
        count
      end

      #: (Integer) -> void
      def reset(code)
        @reset_code = code
        @ended = true
      end

      #: () -> Fields?
      def trailers
        @request_trailers
      end

      #: (Integer, Fields, bool) -> void
      def send_head(status, fields, end_stream)
        check
        if status < 200
          @informational << [status, pairs(fields)]
          return
        end
        raise "a second final response head" if @status != 0

        @status = status
        @fields = pairs(fields)
        @ended = end_stream
      end

      #: (String, bool) -> void
      def send_data(bytes, end_stream)
        check
        raise "DATA before the response head" if @status == 0

        @body.append_as_bytes(bytes)
        @writes << bytes.bytesize if bytes.bytesize > 0
        @ended = end_stream
      end

      #: (Integer, Fields, String) -> void
      def send_response(status, fields, body)
        send_head(status, fields, false)
        send_data(body, true)
      end

      #: (Fields) -> void
      def send_trailers(fields)
        check
        raise "trailers before the response head" if @status == 0

        @trailers_sent = pairs(fields)
        @ended = true
      end

      private

      #: () -> void
      def check
        raise Error.new("STREAM-CANCELLED", "the peer cancelled the request") if @cancelled
        raise "send after the end of the response" if @ended
      end

      #: (Fields) -> Array[Array[String]]
      def pairs(fields)
        Array.new(fields.count) { |i| [fields.name(i), fields.value(i)] }
      end
    end

    # Builds a request for an app under test. fields is an Array of
    # [name, value] pairs after the pseudo-header fields, and a pair
    # named :scheme or :authority replaces the default.
    #: (Transport, String, String, ?Array[Array[String]]) -> Request
    def self.request(transport, method, target, fields = [])
      block = HTTP2::HPACK::Block.new
      scheme = "http"
      authority = "localhost"
      fields.each do |pair|
        scheme = pair[1] if pair[0] == ":scheme"
        authority = pair[1] if pair[0] == ":authority"
      end
      block.add_strings(":method", method)
      block.add_strings(":scheme", scheme)
      block.add_strings(":authority", authority)
      block.add_strings(":path", target)
      length = -1
      fields.each do |pair|
        next if pair[0] == ":scheme" || pair[0] == ":authority"

        block.add_strings(pair[0], pair[1])
        length = pair[1].to_i if pair[0] == "content-length"
      end
      Request.new(Fields.new(block), Body.new(transport, length))
    end

    # Calls the app with a request and a response over a Transport in
    # memory, and returns the Transport. body is a String or an Array
    # of chunks.
    #: (untyped, String, String, ?Array[Array[String]], ?untyped) -> Transport
    def self.call(app, method, target, fields = [], body = nil)
      chunks = body.nil? ? [] : (body.is_a?(Array) ? body : [body])
      transport = Transport.new(chunks)
      request = request(transport, method, target, fields)
      response = Response.new(transport, method == "HEAD")
      app.call(request, response)
      transport
    end
  end
end
