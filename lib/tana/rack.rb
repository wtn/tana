require "tempfile"
require "tana/error"
require "tana/fields"
require "tana/http2/hpack/block"
require "tana/request"
require "tana/response"

module Tana
  # The Rack 3 adapter: a native app that wraps a Rack app. It builds
  # the env from a Tana::Request, calls the Rack app, and writes the
  # status, the headers and the body to the Tana::Response. The choices
  # are in policy/rack.md.
  module Rack
    # rack.input over a Tana::Body: read, gets, each and close of the
    # Rack SPEC. The bytes are BINARY.
    class Input
      NEWLINE = "\n".freeze
      EMPTY = "".freeze

      def initialize(body)
        @body = body
        @buffer = HTTP2::HPACK::Block::EMPTY_BINARY.dup
        @closed = false
      end

      def read(length = nil, buffer = nil)
        if length.nil?
          fill(-1)
          result = @buffer
          @buffer = HTTP2::HPACK::Block::EMPTY_BINARY.dup
        else
          raise ArgumentError, "negative length #{length} given" if length < 0

          fill(length)
          result = @buffer.byteslice(0, length)
          @buffer.bytesplice(0, result.bytesize, EMPTY)
          if result.empty? && length > 0
            buffer&.clear
            return nil
          end
        end
        return result if buffer.nil?

        buffer.replace(result)
      end

      def gets
        scanned = 0
        loop do
          index = @buffer.byteindex(NEWLINE, scanned)
          if index
            line = @buffer.byteslice(0, index + 1)
            @buffer.bytesplice(0, index + 1, EMPTY)
            return line
          end
          scanned = @buffer.bytesize
          break unless more
        end
        return nil if @buffer.empty?

        line = @buffer
        @buffer = HTTP2::HPACK::Block::EMPTY_BINARY.dup
        line
      end

      def each
        while (line = gets)
          yield line
        end
      end

      # The remaining input is not needed.
      def close
        @closed = true
        @buffer.clear
        nil
      end

      private

      # Reads until the buffer has length bytes, or to the end with a
      # negative length.
      def fill(length)
        while length < 0 || @buffer.bytesize < length
          break unless more
        end
      end

      def more
        return false if @closed

        chunk = @body.read
        return false if chunk.nil?

        @buffer.append_as_bytes(chunk)
        true
      end
    end

    # A request body with no bytes: rack.input of an extended CONNECT
    # request, whose tunnel is read through the stream of a streaming
    # body and not through rack.input.
    class NoBody
      def read
        nil
      end
    end

    # Shared frozen rack.input for a bodyless non-tunnel request.
    class EmptyInput
      def read(length = nil, buffer = nil)
        if length.nil? || length == 0
          return buffer ? buffer.replace(HTTP2::HPACK::Block::EMPTY_BINARY) : HTTP2::HPACK::Block::EMPTY_BINARY.dup
        end
        raise ArgumentError, "negative length #{length} given" if length < 0

        buffer&.clear
        nil
      end

      def gets
        nil
      end

      def each
        nil
      end

      def close
        nil
      end
    end

    EMPTY_INPUT = EmptyInput.new.freeze

    # Callable for env["rack.early_hints"], avoiding a Proc + heap env per request.
    class EarlyHints
      def initialize(response)
        @response = response
      end

      def call(headers)
        fields = Fields.new(HTTP2::HPACK::Block.new)
        headers.each do |name, value|
          if value.is_a?(Array)
            value.each { |one| fields.add(name, one) }
          else
            fields.add(name, value)
          end
        end
        @response.informational(103, fields)
      end
    end

    # env["tana.websocket"] of an extended CONNECT request with
    # :protocol websocket: accepts the WebSocket with Tana's own codec.
    class Acceptor
      def initialize(request, response)
        @request = request
        @response = response
      end

      # The subprotocols the client offered.
      def protocols
        @request.websocket_protocols
      end

      # Sends the 200 and returns the Tana::WebSocket::Connection. The
      # app then returns a streaming body, which the adapter calls with
      # the connection on the thread of the request; the status and the
      # headers of that response are not sent.
      def accept(protocol = nil, max_message_size = Tana::WebSocket::Decoder::MAX_MESSAGE_SIZE, extension = nil)
        @response.accept_websocket(@request, protocol, max_message_size, extension)
      end
    end

    # The stream of a Rack streaming body: the request body to read
    # and the response to write.
    class Stream
      def initialize(input, response)
        @input = input
        @response = response
        @read_closed = false
        @closed = false
      end

      def read(length = nil, buffer = nil)
        raise IOError, "not opened for reading" if @read_closed

        buffer.nil? ? @input.read(length) : @input.read(length, buffer)
      end

      def write(*chunks)
        raise IOError, "closed stream" if @closed

        size = 0
        chunks.each do |chunk|
          bytes = chunk.to_s
          @response.write(bytes)
          size += bytes.bytesize
        end
        size
      end

      def <<(chunk)
        write(chunk)
        self
      end

      def flush
        self
      end

      def close_read
        @read_closed = true
        @input.close
        nil
      end

      def close_write
        return nil if @closed

        @closed = true
        @response.finish
        nil
      end

      def close
        close_read
        close_write
      end

      def closed?
        @closed
      end
    end

    # A native app, for Tana::Server.new, that calls a Rack app.
    class Adapter
      SPILL_CHUNK = 65_536
      FILE_CHUNK = 65_536
      # Fields of HTTP/1.1 that a response over HTTP/2 does not have
      # (RFC 9113 8.2.2).
      CONNECTION_FIELDS = ["connection".freeze, "keep-alive".freeze, "proxy-connection".freeze, "transfer-encoding".freeze, "upgrade".freeze].freeze

      REQUEST_METHOD = "REQUEST_METHOD".freeze
      SCRIPT_NAME = "SCRIPT_NAME".freeze
      PATH_INFO = "PATH_INFO".freeze
      QUERY_STRING = "QUERY_STRING".freeze
      REQUEST_URI = "REQUEST_URI".freeze
      SERVER_PROTOCOL = "SERVER_PROTOCOL".freeze
      HTTP_2 = "HTTP/2".freeze
      RACK_URL_SCHEME = "rack.url_scheme".freeze
      RACK_ERRORS = "rack.errors".freeze
      RACK_INPUT = "rack.input".freeze
      RACK_RESPONSE_FINISHED = "rack.response_finished".freeze
      RACK_EARLY_HINTS = "rack.early_hints".freeze
      RACK_PROTOCOL = "rack.protocol".freeze
      TANA_WEBSOCKET = "tana.websocket".freeze
      HTTP_HOST = "HTTP_HOST".freeze
      SERVER_NAME = "SERVER_NAME".freeze
      SERVER_PORT = "SERVER_PORT".freeze
      REMOTE_ADDR = "REMOTE_ADDR".freeze
      CONTENT_LENGTH_KEY = "CONTENT_LENGTH".freeze
      CONTENT_TYPE_KEY = "CONTENT_TYPE".freeze
      CONTENT_LENGTH = "content-length".freeze
      RACK_PREFIX = "rack.".freeze
      RACK_APP = "rack app".freeze
      EMPTY = "".freeze
      COLON = ":".freeze
      RBRACKET = "]".freeze
      DASH = "-".freeze
      UNDERSCORE = "_".freeze
      NEWLINE = "\n".freeze

      # Precomputed Rack CGI env keys indexed by HTTP2::FieldName id.
      # Pseudo-headers and host map to nil (skipped in the header loop).
      CGI_NAMES = HTTP2::FieldName::NAMES.each_with_index.map do |name, id|
        if id == 0 || id <= HTTP2::FieldName::PROTOCOL || id == HTTP2::FieldName::HOST
          nil
        elsif id == HTTP2::FieldName::CONTENT_LENGTH
          CONTENT_LENGTH_KEY
        elsif id == HTTP2::FieldName::CONTENT_TYPE
          CONTENT_TYPE_KEY
        else
          "HTTP_#{name.upcase.tr(DASH, UNDERSCORE)}".freeze
        end
      end.freeze

      # A callable for an exception that the adapter answers with a
      # 500: call(error, context). tana serve sets it to the error hook
      # of the server.
      attr_writer :on_error

      # server_name is SERVER_NAME for a request with no authority.
      # errors is rack.errors.
      def initialize(app, server_name: "localhost", errors: $stderr)
        @app = app
        @server_name = server_name.frozen? ? server_name : server_name.dup.freeze
        @errors = errors
        @on_error = nil
      end

      def call(request, response)
        spill = nil
        env = env(request, response)
        if spill?(request)
          spill = spill(request)
          env[RACK_INPUT] = spill
          # A request with no body has no CONTENT_LENGTH.
          env[CONTENT_LENGTH_KEY] = spill.size.to_s if spill.size > 0
        end
        # The stream of a streaming body reads the tunnel of an extended
        # CONNECT request.
        respond(env, request.protocol ? Input.new(request.body) : env[RACK_INPUT], response)
      ensure
        spill&.close!
      end

      def env(request, response)
        fields = request.fields
        protocol = request.protocol
        length = request.body.length
        input =
          if protocol
            Input.new(NoBody.new)
          elsif length == 0
            EMPTY_INPUT
          else
            Input.new(request.body)
          end
        env = {
          REQUEST_METHOD => request.request_method,
          SCRIPT_NAME => EMPTY,
          PATH_INFO => request.path,
          QUERY_STRING => request.query,
          REQUEST_URI => request.target,
          SERVER_PROTOCOL => request.http_version,
          RACK_URL_SCHEME => request.hop_scheme,
          RACK_ERRORS => @errors,
          RACK_INPUT => input,
          RACK_RESPONSE_FINISHED => [],
          RACK_EARLY_HINTS => EarlyHints.new(response),
        }
        authority = request.forwarded_host || request.authority
        if authority
          env[HTTP_HOST] = authority
          set_authority(env, authority)
        else
          env[SERVER_NAME] = @server_name
        end
        address = request.remote_address
        env[REMOTE_ADDR] = address if address
        env[RACK_PROTOCOL] = [protocol] if protocol
        env[TANA_WEBSOCKET] = Acceptor.new(request, response) if request.websocket?
        block = fields.block
        count = block.count
        index = 0
        while index < count
          id = block.name_id(index)
          index += 1
          if id > 0
            key = CGI_NAMES[id]
            next if key.nil? || env.key?(key)

            env[key] = fields.get(id)
          else
            name = block.name(index - 1)
            next if name.getbyte(0) == 0x3a

            key = "HTTP_#{name.upcase.tr(DASH, UNDERSCORE)}"
            next if env.key?(key)

            env[key] = fields[name]
          end
        end
        if length > 0 && !env.key?(CONTENT_LENGTH_KEY)
          env[CONTENT_LENGTH_KEY] = length < 256 ? Response::SMALL_LENGTHS[length] : length.to_s
        end
        env
      end

      private

      def respond(env, input, response)
        status = 0
        headers = nil
        body = nil
        error = nil
        begin
          status, headers, body = @app.call(env)
          websocket = response.websocket
          if websocket
            # The app accepted through env["tana.websocket"]: the body
            # runs the WebSocket on this thread.
            body.call(websocket) if body.respond_to?(:call)
          elsif unaccepted_tunnel?(env, status, headers)
            # A 2xx to CONNECT is an accepted tunnel (RFC 8441), and the
            # app accepted none.
            @on_error&.call(Tana::Error.new("RACK-CONNECT-UNACCEPTED", "the Rack app answered #{status} to an extended CONNECT request with no rack.protocol header"), RACK_APP)
            response.status = 501
            response.deliver(EMPTY)
          else
            write_head(env, response, status, headers)
            write_body(input, response, body)
          end
        rescue Tana::Error => e
          error = e
          raise if e.rule == "STREAM-CANCELLED" || e.rule == "TIMEOUT-WRITE"

          report(e)
          raise if response.head_sent?

          @on_error&.call(e, RACK_APP)
          response.fields.clear
          response.status = 500
          response.deliver(EMPTY)
        rescue StandardError => e
          error = e
          report(e)
          raise if response.head_sent?

          @on_error&.call(e, RACK_APP)
          response.fields.clear
          response.status = 500
          response.deliver(EMPTY)
        ensure
          close_body(body)
          finished(env, status, headers, error)
        end
      end

      def unaccepted_tunnel?(env, status, headers)
        env.key?(RACK_PROTOCOL) && !headers.key?(RACK_PROTOCOL) && status >= 200 && status < 300
      end

      def write_head(env, response, status, headers)
        accepted = headers[RACK_PROTOCOL]
        if accepted
          unless env[RACK_PROTOCOL]&.include?(accepted)
            raise ArgumentError, "rack.protocol #{accepted.inspect} is not a protocol of the request"
          end

          # HTTP/2 accepts the extended CONNECT request with a 2xx.
          status = 200 if status == 101
        end
        response.status = status
        headers.each do |name, value|
          name = Fields.lowercase(name)
          next if name.start_with?(RACK_PREFIX) || CONNECTION_FIELDS.include?(name)

          if value.is_a?(Array)
            value.each { |one| add_field(response, name, one) }
          else
            add_field(response, name, value)
          end
        end
        response.start_websocket if accepted == "websocket" && status == 200
      end

      def add_field(response, name, value)
        if value.include?(NEWLINE) || value.include?("\r")
          raise ArgumentError, "the header #{name} has a newline in its value, which Rack 3 forbids"
        end

        response.add(name, Fields.trim_ows(value))
      end

      # input is the rack.input the adapter made; the app may have put
      # another object in the env.
      def write_body(input, response, body)
        if body.respond_to?(:to_ary)
          chunks = body.to_ary
          if chunks.length == 1 && !response.head_sent?
            chunk = chunks[0]
            size = chunk.bytesize
            size_text = size < 256 ? Response::SMALL_LENGTHS[size] : size.to_s
            if !response.fields.include?(CONTENT_LENGTH) ||
               response.fields.value_equal?(HTTP2::FieldName::CONTENT_LENGTH, size_text)
              response.deliver(chunk)
              return
            end
          end
          chunks.each { |chunk| response.write(chunk) }
          response.finish
        elsif body.respond_to?(:to_path) && (path = body.to_path)
          File.open(path, "rb") do |file|
            while (chunk = file.read(FILE_CHUNK))
              response.write(chunk)
            end
          end
          response.finish
        elsif body.respond_to?(:each)
          body.each { |chunk| response.write(chunk) }
          response.finish
        elsif body.respond_to?(:call)
          # The head goes out before the call, so a body that reads the
          # request first gets the request bytes from a waiting client.
          response.write(EMPTY)
          body.call(Stream.new(input, response))
          response.finish
        else
          # An invalid body raises here, before the head, and gets a 500.
          body.call(Stream.new(input, response))
          response.finish
        end
      end

      def close_body(body)
        body.close if body.respond_to?(:close)
      rescue StandardError => e
        report(e)
      end

      # Calls the rack.response_finished callables, the last first.
      def finished(env, status, headers, error)
        callbacks = env[RACK_RESPONSE_FINISHED]
        return unless callbacks.is_a?(Array) && !callbacks.empty?

        callbacks.reverse_each do |callback|
          callback.call(env, status, headers, error)
        rescue StandardError => e
          report(e)
        end
      end

      def report(error)
        @errors.puts("#{error.class}: #{error.message}")
        @errors.puts(error.backtrace.first(10).join(NEWLINE)) if error.backtrace
        @errors.flush
      end

      # A body of unknown length that is not a tunnel is read to a
      # Tempfile, so that the Rack app gets CONTENT_LENGTH.
      def spill?(request)
        request.body.length < 0 && request.protocol.nil?
      end

      # The body in a Tempfile at position 0. The server ends a body
      # above Config#max_body_size, and the read then raises.
      def spill(request)
        file = Tempfile.new("tana-rack-input")
        file.binmode
        begin
          while (chunk = request.body.read)
            file.write(chunk)
          end
        rescue StandardError
          file.close!
          raise
        end
        file.rewind
        file
      end

      def set_authority(env, authority)
        colon = authority.rindex(COLON)
        if colon.nil? || authority.end_with?(RBRACKET)
          env[SERVER_NAME] = authority
          return
        end

        port_len = authority.bytesize - colon - 1
        if port_len == 0 || !digits?(authority, colon + 1, port_len)
          env[SERVER_NAME] = authority
          return
        end

        env[SERVER_NAME] = authority.byteslice(0, colon)
        env[SERVER_PORT] = authority.byteslice(colon + 1, port_len)
      end

      def digits?(string, offset, length)
        i = 0
        while i < length
          byte = string.getbyte(offset + i)
          return false if byte < 0x30 || byte > 0x39

          i += 1
        end
        true
      end
    end
  end
end
