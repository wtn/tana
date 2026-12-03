require "socket"
require "tana/error"
require "tana/fields"
require "tana/http2/frame"
require "tana/http2/hpack/block"
require "tana/http2/hpack/decoder"
require "tana/http2/hpack/encoder"

module Tana
  # A small HTTP/2 client for tests, over cleartext with prior
  # knowledge. request sends one request and reads its response. The
  # send_ and read_frame methods write and read single frames, for
  # tests of protocol errors.
  class Client
    class Response
      attr_accessor :status #: Integer
      attr_reader :fields #: Fields
      attr_reader :trailers #: Fields
      attr_reader :body #: String
      # The error code of a RST_STREAM frame, or -1.
      attr_accessor :reset_code #: Integer

      #: () -> void
      def initialize
        @status = 0
        @fields = Fields.new(HTTP2::HPACK::Block.new)
        @trailers = Fields.new(HTTP2::HPACK::Block.new)
        @body = String.new(encoding: Encoding::BINARY)
        @reset_code = -1
      end
    end

    READ_SIZE = 65_536

    # The type, flags, stream id and payload of the frame that
    # read_frame returned last.
    attr_reader :frame_type #: Integer
    attr_reader :frame_flags #: Integer
    attr_reader :frame_stream_id #: Integer
    attr_reader :frame_payload #: String
    # The settings of the server by id.
    attr_reader :settings #: Hash[Integer, Integer]
    # The error code and last stream id of a GOAWAY frame, or -1.
    attr_reader :goaway_code #: Integer
    attr_reader :goaway_last_stream_id #: Integer
    attr_reader :encoder #: HTTP2::HPACK::Encoder
    attr_reader :decoder #: HTTP2::HPACK::Decoder

    #: (String, Integer, ?timeout: Float) -> Client
    def self.tcp(host, port, timeout: 5.0)
      new(TCPSocket.new(host, port), timeout: timeout)
    end

    #: (String, ?timeout: Float) -> Client
    def self.unix(path, timeout: 5.0)
      new(UNIXSocket.new(path), timeout: timeout)
    end

    # io is a TCPSocket, a UNIXSocket or an OpenSSL::SSL::SSLSocket.
    # timeout is the limit in seconds of one read or write of io.
    def initialize(io, timeout: 5.0)
      @io = io
      @io.timeout = timeout if @io.respond_to?(:timeout=)
      @buffer = String.new(encoding: Encoding::BINARY)
      @position = 0
      @encoder = HTTP2::HPACK::Encoder.new
      @decoder = HTTP2::HPACK::Decoder.new
      @settings = {}
      @next_stream_id = 1
      @max_frame_size = HTTP2::Frame::MIN_FRAME_SIZE
      @initial_window = HTTP2::Frame::DEFAULT_WINDOW_SIZE
      @connection_window = HTTP2::Frame::DEFAULT_WINDOW_SIZE
      @stream_window = 0
      @frame_type = -1
      @frame_flags = 0
      @frame_stream_id = 0
      @frame_payload = String.new(encoding: Encoding::BINARY)
      @frame_position = 0
      @header_block = String.new(encoding: Encoding::BINARY)
      @header_end_stream = false
      @goaway_code = -1
      @goaway_last_stream_id = -1
      @window = HTTP2::Frame::DEFAULT_WINDOW_SIZE
      @connection_consumed = 0
      @stream_consumed = 0
    end

    # Sends the connection preface and a SETTINGS frame, and reads up
    # to the SETTINGS frame of the server. window is the receive
    # window of each stream and of the connection, as nginx sets a
    # window of 2**31-1.
    #: (?Integer) -> void
    def start(window = HTTP2::Frame::DEFAULT_WINDOW_SIZE)
      @window = window
      out = String.new(encoding: Encoding::BINARY)
      out << HTTP2::Frame::PREFACE
      if window > HTTP2::Frame::DEFAULT_WINDOW_SIZE
        HTTP2::Frame.write_settings(out, 2)
        HTTP2::Frame.write_setting(out, HTTP2::Frame::SETTINGS_ENABLE_PUSH, 0)
        HTTP2::Frame.write_setting(out, HTTP2::Frame::SETTINGS_INITIAL_WINDOW_SIZE, window)
        HTTP2::Frame.write_window_update(out, 0, window - HTTP2::Frame::DEFAULT_WINDOW_SIZE)
      else
        HTTP2::Frame.write_settings(out, 1)
        HTTP2::Frame.write_setting(out, HTTP2::Frame::SETTINGS_ENABLE_PUSH, 0)
      end
      write(out)
      while true
        type = read_frame
        raise EOFError, "connection closed before the SETTINGS frame of the server" if type < 0

        handle
        break if type == HTTP2::Frame::SETTINGS && (@frame_flags & HTTP2::Frame::FLAG_ACK) == 0
      end
    end

    # Sends a request and reads to the end of its response. fields is
    # an Array of [name, value] pairs that follow the pseudo-header
    # fields. A fields entry named :authority or :scheme replaces the
    # default.
    #: (String, String, ?Array[Array[String]]?, ?String?) -> Response
    def request(method, path, fields = nil, body = nil)
      stream_id = @next_stream_id
      @next_stream_id += 2
      pairs = [[":method", method], [":scheme", "http"], [":authority", "localhost"], [":path", path]]
      if fields
        fields.each do |pair|
          if pair[0] == ":scheme"
            pairs[1] = pair
          elsif pair[0] == ":authority"
            pairs[2] = pair
          else
            pairs << pair
          end
        end
      end
      @stream_window = @initial_window
      send_headers(stream_id, pairs, body.nil?)
      response = Response.new
      send_body(stream_id, body, response) if body
      read_response(stream_id, response)
      response
    end

    # A later request uses a stream id above stream_id.
    #: (Integer, Array[Array[String]], bool) -> void
    def send_headers(stream_id, pairs, end_stream)
      @next_stream_id = stream_id + 2 if stream_id >= @next_stream_id
      block = String.new(encoding: Encoding::BINARY)
      @encoder.start(block)
      pairs.each { |pair| @encoder.field(block, pair[0], pair[1]) }
      out = String.new(encoding: Encoding::BINARY)
      HTTP2::Frame.write_headers(out, stream_id, block, end_stream, @max_frame_size)
      write(out)
    end

    # One DATA frame. Flow control is the business of the caller.
    #: (Integer, String, bool) -> void
    def send_data(stream_id, bytes, end_stream)
      out = String.new(encoding: Encoding::BINARY)
      HTTP2::Frame.write_data(out, stream_id, bytes, 0, bytes.bytesize, end_stream)
      write(out)
    end

    #: (Integer, Integer, Integer, String) -> void
    def send_frame(type, flags, stream_id, payload)
      out = String.new(encoding: Encoding::BINARY)
      HTTP2::Frame.write_header(out, payload.bytesize, type, flags, stream_id)
      out.append_as_bytes(payload)
      write(out)
    end

    #: (String) -> void
    def write(bytes)
      @io.write(bytes)
    end

    # Reads one frame and returns its type, or -1 at the end of the
    # connection. The frame is not checked or acted on.
    #: () -> Integer
    def read_frame
      size = 0
      while true
        size = HTTP2::Frame.size(@buffer, @position, HTTP2::Frame::MAX_FRAME_SIZE)
        break if size > 0

        if @position > 0
          @buffer.bytesplice(0, @position, "")
          @position = 0
        end
        chunk = @io.readpartial(READ_SIZE)
        @buffer.append_as_bytes(chunk)
      end
      @frame_type = HTTP2::Frame.type(@buffer, @position)
      @frame_flags = HTTP2::Frame.flags(@buffer, @position)
      @frame_stream_id = HTTP2::Frame.stream_id(@buffer, @position)
      @frame_payload = @buffer.byteslice(@position + HTTP2::Frame::HEADER_SIZE, size - HTTP2::Frame::HEADER_SIZE)
      @frame_position = @position
      @position += size
      @frame_type
    rescue EOFError, Errno::ECONNRESET, Errno::EPIPE
      @frame_type = -1
    end

    # Reads frames up to the end of the connection and returns the
    # count of frames read.
    #: () -> Integer
    def read_to_close
      count = 0
      while read_frame >= 0
        handle
        count += 1
      end
      count
    end

    # Acts on the frame that read_frame returned: records SETTINGS,
    # acknowledges SETTINGS and PING, adds WINDOW_UPDATE to the send
    # windows, records GOAWAY.
    #: () -> void
    def handle
      payload = @frame_payload
      case @frame_type
      when HTTP2::Frame::SETTINGS
        return if (@frame_flags & HTTP2::Frame::FLAG_ACK) != 0

        i = 0
        while i < payload.bytesize / 6
          id = (payload.getbyte(i * 6) << 8) | payload.getbyte((i * 6) + 1)
          apply_setting(id, HTTP2::Frame.uint32(payload, (i * 6) + 2))
          i += 1
        end
        out = String.new(encoding: Encoding::BINARY)
        HTTP2::Frame.write_settings_ack(out)
        write(out)
      when HTTP2::Frame::PING
        return if (@frame_flags & HTTP2::Frame::FLAG_ACK) != 0

        out = String.new(encoding: Encoding::BINARY)
        HTTP2::Frame.write_ping(out, true, payload, 0)
        write(out)
      when HTTP2::Frame::WINDOW_UPDATE
        increment = HTTP2::Frame.uint31(payload, 0)
        if @frame_stream_id == 0
          @connection_window += increment
        else
          @stream_window += increment
        end
      when HTTP2::Frame::GOAWAY
        @goaway_last_stream_id = HTTP2::Frame.uint31(payload, 0)
        @goaway_code = HTTP2::Frame.uint32(payload, 4)
      end
    end

    #: () -> void
    def close
      @io.close
      nil
    end

    private

    #: (Integer, Integer) -> void
    def apply_setting(id, value)
      @settings[id] = value
      case id
      when HTTP2::Frame::SETTINGS_HEADER_TABLE_SIZE
        @encoder.max_table_size = value
      when HTTP2::Frame::SETTINGS_MAX_FRAME_SIZE
        @max_frame_size = value
      when HTTP2::Frame::SETTINGS_INITIAL_WINDOW_SIZE
        @stream_window += value - @initial_window
        @initial_window = value
      end
    end

    # Sends the body within the send windows and the frame size of the
    # server, reading frames while a window is empty.
    #: (Integer, String, Response) -> void
    def send_body(stream_id, body, response)
      offset = 0
      total = body.bytesize
      while true
        length = total - offset
        length = @max_frame_size if length > @max_frame_size
        length = @connection_window if length > @connection_window
        length = @stream_window if length > @stream_window
        if length > 0 || total == offset
          out = String.new(encoding: Encoding::BINARY)
          HTTP2::Frame.write_data(out, stream_id, body, offset, length, offset + length == total)
          write(out)
          offset += length
          @connection_window -= length
          @stream_window -= length
          return if offset == total
        else
          return if read_stream_frame(stream_id, response)
        end
      end
    end

    #: (Integer, Response) -> void
    def read_response(stream_id, response)
      until read_stream_frame(stream_id, response)
      end
    end

    # Reads one frame into the response. Returns true at the end of
    # the stream or of the connection.
    #: (Integer, Response) -> bool
    def read_stream_frame(stream_id, response)
      type = read_frame
      return true if type < 0

      handle
      return type == HTTP2::Frame::GOAWAY && @goaway_last_stream_id < stream_id if @frame_stream_id != stream_id

      HTTP2::Frame.check(@buffer, @frame_position)
      case type
      when HTTP2::Frame::HEADERS
        @header_block = String.new(encoding: Encoding::BINARY)
        @header_end_stream = (@frame_flags & HTTP2::Frame::FLAG_END_STREAM) != 0
        offset = HTTP2::Frame.content_offset(@buffer, @frame_position)
        @header_block.append_as_bytes(@buffer.byteslice(offset, HTTP2::Frame.content_length(@buffer, @frame_position)))
        return header_block_end(response) if (@frame_flags & HTTP2::Frame::FLAG_END_HEADERS) != 0
      when HTTP2::Frame::CONTINUATION
        @header_block.append_as_bytes(@frame_payload)
        return header_block_end(response) if (@frame_flags & HTTP2::Frame::FLAG_END_HEADERS) != 0
      when HTTP2::Frame::DATA
        offset = HTTP2::Frame.content_offset(@buffer, @frame_position)
        response.body.append_as_bytes(@buffer.byteslice(offset, HTTP2::Frame.content_length(@buffer, @frame_position)))
        ended = (@frame_flags & HTTP2::Frame::FLAG_END_STREAM) != 0
        # Returns window in steps of half the window, as a proxy does.
        @connection_consumed += @frame_payload.bytesize
        @stream_consumed = ended ? 0 : @stream_consumed + @frame_payload.bytesize
        if @connection_consumed * 2 >= @window || @stream_consumed * 2 >= @window
          out = String.new(encoding: Encoding::BINARY)
          if @connection_consumed * 2 >= @window
            HTTP2::Frame.write_window_update(out, 0, @connection_consumed)
            @connection_consumed = 0
          end
          if @stream_consumed * 2 >= @window
            HTTP2::Frame.write_window_update(out, stream_id, @stream_consumed)
            @stream_consumed = 0
          end
          write(out)
        end
        return ended
      when HTTP2::Frame::RST_STREAM
        response.reset_code = HTTP2::Frame.uint32(@frame_payload, 0)
        return true
      end
      false
    end

    # Decodes the header block into the fields of the response, or
    # into the trailers after a final status. Returns true at the end
    # of the stream.
    #: (Response) -> bool
    def header_block_end(response)
      final = response.status >= 200
      fields = final ? response.trailers : response.fields
      fields.block.clear unless final
      @decoder.decode(@header_block, 0, @header_block.bytesize, fields.block)
      response.status = (fields[":status"] || "0").to_i unless final
      @header_end_stream
    end
  end
end
