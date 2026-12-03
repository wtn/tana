require "tana/error"
require "tana/http2/field_name"
require "tana/fields"
require "tana/http2/hpack/block"
require "tana/request"
require "tana/response/cookies"
require "tana/send_file"
require "tana/sse"
require "tana/transport"
require "tana/websocket/connection"
require "tana/websocket/extension"

module Tana
  # The response of one request. The app sets status and fields, then
  # calls write for each piece of the body and finish at the end, or
  # calls deliver with the whole body.
  #
  # The transport has send_head(status, fields, end_stream),
  # send_data(bytes, end_stream), send_trailers(fields), cancelled?, and
  # send_response(status, fields, body) for a head and a whole body in
  # one step.
  # send_data waits while the peer accepts no more bytes.
  class Response
    CONTENT_LENGTH = HTTP2::FieldName::NAMES[HTTP2::FieldName::CONTENT_LENGTH]
    SMALL_LENGTHS = Array.new(256) { |n| n.to_s.freeze }.freeze
    WEBSOCKET_VERSION = "sec-websocket-version".freeze
    WEBSOCKET_ACCEPT = "sec-websocket-accept".freeze
    WEBSOCKET_PROTOCOL = "sec-websocket-protocol".freeze
    WEBSOCKET_EXTENSIONS = "sec-websocket-extensions".freeze

    attr_reader :status #: Integer
    attr_reader :fields #: Fields
    # The count of body bytes written.
    attr_reader :written #: Integer

    # head is true for the response to a HEAD request, which has no
    # body.
    #: (Transport, bool) -> void
    def initialize(transport, head)
      @transport = transport
      @head = head
      @status = 200
      @fields = Fields.new(HTTP2::HPACK::Block.new)
      @trailers = nil
      @head_sent = false
      @ended = false
      @finished = false
      @written = 0
      @content_length = -1
      @finished_callback = nil
      @websocket = nil
      @websocket_idle = WebSocket::Connection::IDLE_TIMEOUT
      @websocket_pong = WebSocket::Connection::PONG_TIMEOUT
      @websocket_close = WebSocket::Connection::CLOSE_TIMEOUT
      @websocket_input = nil
      @websocket_max_pending_bytes = WebSocket::Connection::MAX_PENDING_BYTES
    end

    # The bound of enqueue that accept_websocket gives the connection.
    attr_writer :websocket_max_pending_bytes #: Integer
    # The limits on an incomplete message, set by the server.
    attr_accessor :websocket_input

    # Sets the timeouts that accept_websocket gives the connection. The
    # server calls this with the values of its config.
    #: (Float, Float, Float) -> void
    def websocket_timeouts(idle, pong, close)
      @websocket_idle = idle
      @websocket_pong = pong
      @websocket_close = close
    end

    # The connection of accept_websocket, or nil.
    attr_reader :websocket #: WebSocket::Connection?

    # A final status, 200 to 599.
    #: (Integer) -> void
    def status=(status)
      raise Error.new("RESPONSE-HEAD-SENT", "the status is set after the response head was sent") if @head_sent
      raise Error.new("RESPONSE-STATUS", "status #{status} is not in 200 to 599") if !status.is_a?(Integer) || status < 200 || status > 599

      @status = status
    end

    # The value of a response field, or nil.
    #: (String) -> String?
    def [](name)
      @fields[name]
    end

    # Sets a response field, in place of its earlier occurrences.
    #: (String, String) -> void
    def []=(name, value)
      raise Error.new("RESPONSE-HEAD-SENT", "field #{name} is set after the response head was sent") if @head_sent

      @fields.set(name, value)
    end

    # Adds an occurrence of a response field, as for set-cookie.
    #: (String, String) -> void
    def add(name, value)
      raise Error.new("RESPONSE-HEAD-SENT", "field #{name} is added after the response head was sent") if @head_sent

      @fields.add(name, value)
    end

    # The trailer fields, sent by finish.
    #: () -> Fields
    def trailers
      @trailers ||= Fields.new(HTTP2::HPACK::Block.new)
    end

    # Sends an informational response, such as 103 with link fields.
    #: (Integer, Fields) -> void
    def informational(status, fields)
      raise Error.new("RESPONSE-HEAD-SENT", "informational response after the response head was sent") if @head_sent
      if !status.is_a?(Integer) || status < 100 || status > 199 || status == 101
        raise Error.new("RESPONSE-STATUS", "status #{status} is not an informational status of HTTP/2")
      end

      fields.check_response
      @transport.send_head(status, fields, false)
    end

    # Sends a piece of the body, after the response head when the head
    # is unsent. Waits while the peer accepts no more bytes.
    #: (String) -> void
    def write(bytes)
      raise Error.new("RESPONSE-FINISHED", "write after the response was finished") if @finished

      size = bytes.bytesize
      prepare_head unless @head_sent
      if @content_length >= 0 && @written + size > @content_length
        raise Error.new("RESPONSE-CONTENT-LENGTH", "the body passes the content-length of #{@content_length}")
      end
      send_head(false) unless @head_sent
      return if size == 0 || @ended

      @written += size
      @transport.send_data(bytes, false)
    end

    # Ends the response: sends the response head when the head is
    # unsent, then the trailers or the end of the body.
    #: () -> void
    def finish
      return if @finished

      trailers = @trailers
      has_trailers = !trailers.nil? && trailers.count > 0 && body?
      prepare_head unless @head_sent
      check_length
      trailers.check_response_trailers if has_trailers
      send_head(!has_trailers) unless @head_sent
      if has_trailers
        @transport.send_trailers(trailers)
      elsif !@ended
        @transport.send_data(HTTP2::HPACK::Block::EMPTY, true)
      end
      finished
    end

    # Sends the whole response with body as its content, and sets
    # content-length.
    #: (String) -> void
    def deliver(body)
      raise Error.new("RESPONSE-HEAD-SENT", "deliver after the response head was sent") if @head_sent

      trailers = @trailers
      if trailers && trailers.count > 0 && body?
        trailers.check_response_trailers
        @fields.delete(CONTENT_LENGTH)
        write(body)
        finish
        return
      end

      if body? || (@head && @status != 204 && @status != 205 && @status != 304)
        size = body.bytesize
        length_text = size < 256 ? SMALL_LENGTHS[size] : size.to_s
        @fields.set(CONTENT_LENGTH, length_text) unless @fields.value_equal?(HTTP2::FieldName::CONTENT_LENGTH, length_text)
      end
      if !body? || body.bytesize == 0
        prepare_head
        send_head(true)
      else
        @fields.check_response
        @content_length = body.bytesize
        @head_sent = true
        @written = body.bytesize
        @ended = true
        @transport.send_response(@status, @fields, body)
      end
      finished
    end

    # Accepts an extended CONNECT request with :protocol websocket
    # (RFC 8441): sends the response head with status 200 and returns
    # the connection. protocol is the subprotocol the app selects, one
    # of request.websocket_protocols, or nil for none. Raises
    # WEBSOCKET-VERSION for a request whose sec-websocket-version is
    # not 13. extension is the result of
    # Tana::WebSocket::Deflate.negotiate, or nil for no compression.
    # The stream stays open until the connection is closed.
    #: (Request, ?String?, ?Integer, ?WebSocket::Extension?) -> WebSocket::Connection
    def accept_websocket(request, protocol = nil, max_message_size = WebSocket::Decoder::MAX_MESSAGE_SIZE, extension = nil)
      raise Error.new("RESPONSE-HEAD-SENT", "accept_websocket after the response head was sent") if @head_sent
      if request[WEBSOCKET_VERSION] != WebSocket::VERSION
        raise Error.new("WEBSOCKET-VERSION", "websocket: sec-websocket-version is not #{WebSocket::VERSION}")
      end

      unless protocol.nil?
        unless request.websocket_protocols.include?(protocol)
          raise Error.new("RESPONSE-WEBSOCKET-PROTOCOL", "the subprotocol #{protocol.inspect} is not one the client offered")
        end

        @fields.set(WEBSOCKET_PROTOCOL, protocol)
      end
      @fields.set(WEBSOCKET_EXTENSIONS, extension.response_value) unless extension.nil?
      start_websocket
      websocket = WebSocket::Connection.new(@transport, max_message_size, extension)
      websocket.idle_timeout = @websocket_idle
      websocket.pong_timeout = @websocket_pong
      websocket.close_timeout = @websocket_close
      websocket.max_pending_bytes = @websocket_max_pending_bytes
      websocket.input_limit = @websocket_input
      @websocket = websocket
      finished
      websocket
    rescue StandardError
      extension&.close
      raise
    end

    # Accepts the handshake when the app provides its own frame codec.
    #: () -> void
    def start_websocket
      raise Error.new("RESPONSE-HEAD-SENT", "WebSocket after the response head was sent") if @head_sent
      if @fields.include?(CONTENT_LENGTH)
        raise Error.new("RESPONSE-WEBSOCKET-FIELD", "content-length in the response to an extended CONNECT request")
      end

      @status = 200
      # HTTP/1 generates the accept field from the key. HTTP/2 omits it.
      @fields.delete(WEBSOCKET_ACCEPT)
      @fields.check_response
      @head_sent = true
      @transport.send_websocket(@fields)
    end

    # Starts a Server-Sent Events stream (WHATWG HTML 9.2). When called
    # with a block, yields the Tana::SSE stream and closes it on return.
    #: () -> SSE
    def sse
      stream = SSE.new(self)
      if block_given?
        begin
          yield stream
        ensure
          stream.close
        end
      end
      stream
    end

    # Streams the file at path with ETag / If-None-Match /
    # If-Modified-Since (304), Range / If-Range (206 / 416), and MIME
    # type detection.
    #: (String, ?root: String?, ?request: Request?, ?content_type: String?, ?filename: String?, ?disposition: String?, ?chunk_size: Integer, ?precompressed: bool) -> void
    def send_file(path, root: nil, request: nil, content_type: nil, filename: nil, disposition: nil, chunk_size: SendFile::CHUNK_SIZE, precompressed: false)
      SendFile.deliver(
        self,
        path,
        root: root,
        request: request,
        content_type: content_type,
        filename: filename,
        disposition: disposition,
        chunk_size: chunk_size,
        precompressed: precompressed,
      )
    end

    # Attempts file streaming through the underlying transport.
    # Returns true when the transport sent head + file body directly.
    #: (File, Integer, Integer) -> bool
    def send_file_body(file, offset, length)
      return false if @head_sent || !body?

      prepare_head
      return false unless @transport.send_file_stream(@status, @fields, file, offset, length)

      @head_sent = true
      @written = length
      @ended = true
      @finished = true
      callback = @finished_callback
      callback.call(self) unless callback.nil?
      true
    end

    # Full Rack hijack transfers HTTP/1 response framing to the app.
    def hijackable?
      !@head_sent && @transport.respond_to?(:hijackable?) && @transport.hijackable?
    end

    def hijack(unread)
      raise IOError, "HTTP connection cannot be hijacked" unless hijackable?

      io = @transport.hijack(unread)
      @status = 0
      @head_sent = true
      @ended = true
      finished
      io
    rescue StandardError
      io&.close
      raise
    end

    # True after the response head was sent or the app took over the socket.
    #: () -> bool
    def head_sent?
      @head_sent
    end

    #: () -> bool
    def finished?
      @finished
    end

    # True after the peer gave up on the request. A write after that
    # point raises.
    #: () -> bool
    def cancelled?
      @transport.cancelled?
    end

    #: () -> bool
    def draining?
      @transport.draining?
    end

    # An object with call(response), called once when the response is
    # finished. The type of the callback is left to inference.
    # @rbs return: void
    def on_finish(callback)
      @finished_callback = callback
    end

    private

    # False for a response that has no content: to HEAD, and with
    # status 204, 205 or 304 (RFC 9110 6.4.1, 15.3.6).
    #: () -> bool
    def body?
      !@head && @status != 204 && @status != 205 && @status != 304
    end

    #: (bool) -> void
    def send_head(end_stream)
      end_stream ||= !body?
      @head_sent = true
      @transport.send_head(@status, @fields, end_stream)
      @ended = end_stream
    end

    # Checks the fields before committing the response.
    #: () -> void
    def prepare_head
      @fields.check_response
      @content_length = -1
      if @status == 204
        @fields.delete(CONTENT_LENGTH)
      elsif @status == 205
        zero = SMALL_LENGTHS[0]
        @fields.set(CONTENT_LENGTH, zero) unless @fields.value_equal?(HTTP2::FieldName::CONTENT_LENGTH, zero)
      else
        length = @fields.get(HTTP2::FieldName::CONTENT_LENGTH)
        if length
          i = 0
          while i < length.bytesize
            byte = length.getbyte(i)
            break if byte < 0x30 || byte > 0x39

            i += 1
          end
          if i == 0 || i < length.bytesize
            raise Error.new("RESPONSE-CONTENT-LENGTH", "invalid content-length")
          end
          @content_length = length.to_i if body?
        end
      end
    end

    #: () -> void
    def check_length
      return if @content_length < 0 || @written == @content_length

      raise Error.new("RESPONSE-CONTENT-LENGTH", "the body has #{@written} bytes and content-length is #{@content_length}")
    end

    #: () -> void
    def finished
      @finished = true
      callback = @finished_callback
      @finished_callback = nil
      callback.call(self) if callback
    end
  end
end
