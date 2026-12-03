require "tana/body"
require "tana/cookie"
require "tana/error"
require "tana/http2/field_name"
require "tana/field_value/accept_encoding"
require "tana/field_value/content_type"
require "tana/fields"
require "tana/multipart"
require "tana/multipart/form"
require "tana/query"

module Tana
  # A request as the app reads it. Method, path and query are the raw
  # bytes of the request, with no percent-decoding.
  class Request
    FORM = "application/x-www-form-urlencoded".freeze
    MULTIPART = "multipart/form-data".freeze
    COOKIE = "cookie".freeze
    CONTENT_TYPE = "content-type".freeze
    EMPTY = "".freeze
    QUESTION = "?".freeze
    HTTP = "http".freeze
    HTTPS = "https".freeze
    HTTP_2 = "HTTP/2".freeze
    HTTP_1_1 = "HTTP/1.1".freeze
    HTTP_1_0 = "HTTP/1.0".freeze
    CONNECT = "CONNECT".freeze
    WEBSOCKET = "websocket".freeze
    WEBSOCKET_PROTOCOL = "sec-websocket-protocol".freeze
    # Clients send tokens of some kilobytes in this field.
    MAX_WEBSOCKET_PROTOCOL = 8192
    LAST_EVENT_ID = "last-event-id".freeze

    attr_reader :fields #: Fields
    attr_reader :body #: Body
    # The address of the client as the server resolved it, or nil.
    attr_accessor :remote_address #: String?
    # The TCP listener port, or zero for a request without one.
    attr_accessor :local_port #: Integer
    # The scheme of the connection the request arrived on: http for a
    # cleartext listener and https for a TLS listener. scheme is the :scheme field, which a proxy
    # sets for the hop of the client.
    attr_accessor :hop_scheme #: String
    # The outer host reported by a trusted proxy, or nil.
    attr_accessor :forwarded_host #: String?
    # The wire protocol version: HTTP/2, HTTP/1.1 or HTTP/1.0.
    attr_accessor :http_version #: String

    #: (Fields, Body) -> void
    def initialize(fields, body)
      @fields = fields
      @body = body
      @remote_address = nil
      @local_port = 0
      @hop_scheme = HTTP
      @forwarded_host = nil
      @http_version = HTTP_2
      @accepted_encodings = nil
      @request_method = nil
      @target = nil
      @path = nil
      @query = nil
      @query_params = nil
      @cookies = nil
      @content_type = nil
      @form = nil
      @form_error = nil
      @files = nil
      @websocket_protocols = nil
    end

    #: () -> Integer
    def accepted_encodings
      @accepted_encodings ||= FieldValue::AcceptEncoding.parse(@fields)
    end

    #: () -> String
    def request_method
      @request_method ||= @fields.get(HTTP2::FieldName::METHOD) || ""
    end

    # http or https, as the last hop sent the request.
    #: () -> String
    def scheme
      @fields.get(HTTP2::FieldName::SCHEME) || ""
    end

    # The value of :authority, or of host for a request with no
    # :authority, or nil.
    #: () -> String?
    def authority
      @fields.get(HTTP2::FieldName::AUTHORITY) || @fields.get(HTTP2::FieldName::HOST)
    end

    # The value of :path: the path and the query.
    #: () -> String
    def target
      @target ||= @fields.get(HTTP2::FieldName::PATH) || ""
    end

    # The part of the target before the first "?".
    #: () -> String
    def path
      @path ||= split_target(false)
    end

    # The part of the target after the first "?", or "".
    #: () -> String
    def query
      @query ||= split_target(true)
    end

    # The pairs of the query, decoded. Raises a Tana::Error with a
    # QUERY- rule for a query outside the policy.
    #: () -> Query
    def query_params
      @query_params ||= Query.parse(query)
    end

    # The pairs of the cookie fields. A request with no cookie field
    # has no pairs.
    #: () -> Cookie
    def cookies
      @cookies ||= Cookie.parse(@fields[COOKIE] || EMPTY)
    end

    # The number of cookie pairs that Tana::Cookie skipped, and 0 when
    # the app did not read the cookies.
    #: () -> Integer
    def cookies_skipped
      cookies = @cookies
      cookies.nil? ? 0 : cookies.skipped
    end

    # The parsed content-type field, or nil for a request with none.
    # Raises a Tana::Error with a CONTENT-TYPE- rule.
    #: () -> FieldValue::ContentType?
    def content_type
      return @content_type unless @content_type.nil?

      value = @fields[CONTENT_TYPE]
      return nil if value.nil?

      parser = FieldValue::ContentType.new
      parser.parse(value)
      @content_type = parser
    end

    # The text fields of an application/x-www-form-urlencoded or
    # multipart/form-data body, read from the body on the first call.
    # A request with another content-type has no fields. The file
    # parts of a multipart body go to files, a Tana::Multipart::Sink,
    # which is closed at the end of the request; with no sink, a file
    # part raises MULTIPART-FILE. Raises a
    # Tana::Error for a body outside the policy, and
    # REQUEST-CHARSET for a charset other than UTF-8.
    #: (?Multipart::Sink?, ?Integer) -> Query
    def form(files = nil, max_length = Query::FORM_MAX_LENGTH)
      form = @form
      return form unless form.nil?

      failure = @form_error
      raise failure if failure

      @files = files
      @form = read_form(files, max_length)
    rescue Error => e
      @form_error = e
      raise
    end

    # Closes the files sink passed to form. The server calls this at
    # the end of the request.
    #: () -> void
    def close
      files = @files
      @files = nil
      files.close unless files.nil?
    end

    # The value of :protocol for an extended CONNECT request, or nil.
    #: () -> String?
    def protocol
      @fields.get(HTTP2::FieldName::PROTOCOL)
    end

    # Whether the request is an extended CONNECT request for a
    # WebSocket (RFC 8441 section 5).
    #: () -> bool
    def websocket?
      request_method == CONNECT && protocol == WEBSOCKET
    end

    # The subprotocols the client offered in sec-websocket-protocol,
    # in order. Raises WEBSOCKET-PROTOCOL for a value that is not a
    # list of tokens.
    #: () -> Array[String]
    def websocket_protocols
      return @websocket_protocols if @websocket_protocols

      value = @fields[WEBSOCKET_PROTOCOL]
      raise Error.new("WEBSOCKET-PROTOCOL", "empty sec-websocket-protocol") if value && value.empty?

      @websocket_protocols = parse_protocols(value || EMPTY)
    end

    # The Last-Event-ID field sent by an EventSource client on reconnect,
    # or nil.
    #: () -> String?
    def last_event_id
      @fields[LAST_EVENT_ID]
    end

    # The value of a field, or nil. See Tana::Fields#[].
    #: (String) -> String?
    def [](name)
      @fields[name]
    end

    # The trailer fields, or nil. Present after the end of the body.
    #: () -> Fields?
    def trailers
      @body.trailers
    end

    # A request with the method, the target and the client address alone,
    # for the access log after the app returned.
    #: () -> Request
    def summary
      block = HTTP2::HPACK::Block.new
      block.add_known(HTTP2::FieldName::METHOD, request_method)
      block.add_known(HTTP2::FieldName::PATH, target)
      copy = Request.new(Fields.new(block), @body)
      copy.remote_address = @remote_address
      copy
    end

    private

    # 1#token of RFC 6455 4.3, with optional SP and HTAB around a
    # comma.
    #: (String) -> Array[String]
    def parse_protocols(value)
      out = []
      stop = value.bytesize
      if stop > MAX_WEBSOCKET_PROTOCOL
        raise Error.new("WEBSOCKET-PROTOCOL", "websocket: sec-websocket-protocol is longer than #{MAX_WEBSOCKET_PROTOCOL} bytes")
      end

      position = 0
      while position < stop
        position += 1 while position < stop && (value.getbyte(position) == 0x20 || value.getbyte(position) == 0x09)
        start = position
        position += 1 while position < stop && token?(value.getbyte(position))
        last = position
        position += 1 while position < stop && (value.getbyte(position) == 0x20 || value.getbyte(position) == 0x09)
        if last == start || (position < stop && value.getbyte(position) != 0x2c)
          raise Error.new("WEBSOCKET-PROTOCOL", "websocket: sec-websocket-protocol is not a list of tokens at byte #{position}")
        end

        out << value.byteslice(start, last - start)
        position += 1
        raise Error.new("WEBSOCKET-PROTOCOL", "websocket: sec-websocket-protocol ends with a comma") if position == stop
      end
      out
    end

    # tchar of RFC 9110 5.6.2.
    #: (Integer) -> bool
    def token?(byte)
      return true if (byte >= 0x30 && byte <= 0x39) || (byte >= 0x41 && byte <= 0x5a) || (byte >= 0x61 && byte <= 0x7a)

      byte == 0x21 || (byte >= 0x23 && byte <= 0x27) || byte == 0x2a || byte == 0x2b || byte == 0x2d || byte == 0x2e ||
        byte == 0x5e || byte == 0x5f || byte == 0x60 || byte == 0x7c || byte == 0x7e
    end

    #: (Multipart::Sink?, Integer) -> Query
    def read_form(files, max_length)
      type = content_type
      return Query.new([], []) if type.nil?

      essence = type.essence
      return Query.new([], []) if essence != FORM && essence != MULTIPART
      unless type.utf8?
        raise Error.new("REQUEST-CHARSET", "request: the charset of the form body is not UTF-8")
      end
      if essence == FORM
        if @body.length > max_length
          raise Error.new(Query::FORM_LENGTH, "#{Query::FORM}: longer than #{max_length} bytes")
        end
        raw = String.new(encoding: Encoding::BINARY)
        while (chunk = @body.read)
          if raw.bytesize + chunk.bytesize > max_length
            raise Error.new(Query::FORM_LENGTH, "#{Query::FORM}: longer than #{max_length} bytes")
          end
          raw.append_as_bytes(chunk)
        end
        return Query.parse_form(raw, max_length)
      end

      boundary = type.boundary
      raise Error.new("MULTIPART-BOUNDARY-PARAMETER", "multipart: the content-type has no boundary parameter") if boundary.nil?

      form = Multipart::Form.new(files, Multipart::Form::MAX_FIELD_BYTES, max_length)
      parser = Multipart.new(boundary, form)
      while (chunk = @body.read)
        parser.feed(chunk)
      end
      parser.finish
      names = []
      values = []
      index = 0
      while index < form.count
        names << form.name(index)
        values << form.value(index)
        index += 1
      end
      Query.new(names, values)
    end

    #: (bool) -> String
    def split_target(after)
      target = target()
      mark = target.byteindex(QUESTION)
      if mark.nil?
        after ? EMPTY : target
      elsif after
        target.byteslice(mark + 1, target.bytesize - mark - 1)
      else
        target.byteslice(0, mark)
      end
    end
  end
end
