require "tana/error"
require "tana/http2/field_name"
require "tana/field_value/address"
require "tana/fields"
require "tana/http2/hpack/block"

module Tana
  module HTTP2
    # The field rules of an HTTP/2 request (RFC 9113 8.2, 8.3 and 8.5,
    # RFC 8441 section 4) and the narrower rules of Tana. The policy
    # entries are in docs/policy/request_fields.md.
    module RequestFields
      CONNECTION = FieldName.id("connection")
      KEEP_ALIVE = FieldName.id("keep-alive")
      PROXY_CONNECTION = FieldName.id("proxy-connection")
      TRANSFER_ENCODING = FieldName.id("transfer-encoding")
      UPGRADE = FieldName.id("upgrade")
      TE = FieldName.id("te")

      TRAILERS = "trailers".freeze
      EMPTY = "".freeze
      CONNECT = "CONNECT".freeze
      OPTIONS = "OPTIONS".freeze

      MAX_CONTENT_LENGTH_DIGITS = 18

      # Checks the fields of a request. Returns the value of
      # content-length, or -1 for a request with no content-length field.
      #: (Fields, ?String) -> Integer
      def self.check(fields, health_path = EMPTY)
        block = fields.block
        method = -1
        scheme = -1
        authority = -1
        path = -1
        protocol = -1
        host = -1
        content_length = -1
        regular = false
        fields.check
        clean = Fields::BULK_SCAN && block.bytes.count(Fields::VALUE_CONTROLS) == 0
        i = 0
        while i < block.count
          id = block.name_id(i)
          check_value(block, i, clean)
          if pseudo?(block, i)
            if regular
              raise Error.new("REQUEST-PSEUDO-ORDER", "pseudo-header field #{block.name(i)} after a regular field (RFC 9113 8.3)")
            end

            case id
            when FieldName::METHOD then method = i
            when FieldName::SCHEME then scheme = i
            when FieldName::AUTHORITY then authority = i
            when FieldName::PATH then path = i
            when FieldName::PROTOCOL then protocol = i
            else
              raise Error.new("REQUEST-PSEUDO-UNKNOWN", "pseudo-header field #{block.name(i)} is not a request field (RFC 9113 8.3)")
            end
          else
            regular = true
            check_name(block, i)
            host = i if id == FieldName::HOST
            content_length = content_length(block, i) if id == FieldName::CONTENT_LENGTH
          end
          i += 1
        end

        raise Error.new("REQUEST-PSEUDO-MISSING", "request without :method (RFC 9113 8.3.1)") if method < 0

        check_method(block, method)
        check_scheme(block, scheme) if scheme >= 0
        connect = block.value_equal?(method, CONNECT)
        if connect
          check_connect(block, scheme, authority, path, protocol)
        else
          if protocol >= 0
            raise Error.new("REQUEST-CONNECT", ":protocol on a request other than CONNECT (RFC 8441 section 4)")
          end
          raise Error.new("REQUEST-PSEUDO-MISSING", "request without :scheme (RFC 9113 8.3.1)") if scheme < 0
          raise Error.new("REQUEST-PSEUDO-MISSING", "request without :path (RFC 9113 8.3.1)") if path < 0
        end
        check_path(block, path, method) if path >= 0
        # A request for the health path passes with no host: the HTTP
        # check of HAProxy sends none.
        if authority < 0 && host < 0 && !(path >= 0 && !health_path.empty? && block.value_equal?(path, health_path))
          raise Error.new("REQUEST-HOST-MISSING", "request with no :authority and no host (RFC 9113 8.3.1, RFC 9112 3.2)")
        end

        check_authority(block, authority) if authority >= 0
        check_authority(block, host) if host >= 0
        if host >= 0 && authority >= 0 && !same_authority?(block, host, authority, scheme)
          raise Error.new("REQUEST-HOST-MISMATCH", "host differs from :authority (RFC 9113 8.3.1)")
        end
        if connect && protocol < 0
          raise Error.new("REQUEST-CONNECT-PLAIN", "CONNECT without :protocol is not served")
        end
        content_length
      end

      #: (HPACK::Block, Integer) -> void
      def self.check_method(block, index)
        bytes = block.bytes
        start = block.value_offset(index)
        stop = start + block.value_length(index)
        i = start
        while i < stop
          b = bytes.getbyte(i)
          break unless (b >= 48 && b <= 57) || (b >= 65 && b <= 90) || (b >= 97 && b <= 122) ||
            b == 33 || (b >= 35 && b <= 39) || b == 42 || b == 43 || b == 45 || b == 46 ||
            b == 94 || b == 95 || b == 96 || b == 124 || b == 126

          i += 1
        end
        raise Error.new("REQUEST-METHOD", ":method must be a token") if i == start || i < stop
      end

      #: (HPACK::Block, Integer) -> void
      def self.check_scheme(block, index)
        return if block.value_equal?(index, "http".freeze) || block.value_equal?(index, "https".freeze)

        raise Error.new("REQUEST-SCHEME", "expected http or https")
      end

      # Checks the fields of a trailer section.
      #: (Fields) -> void
      def self.check_trailers(fields)
        block = fields.block
        clean = Fields::BULK_SCAN && block.bytes.count(Fields::VALUE_CONTROLS) == 0
        i = 0
        while i < block.count
          if pseudo?(block, i)
            raise Error.new("REQUEST-TRAILER-PSEUDO", "pseudo-header field #{block.name(i)} in a trailer section (RFC 9113 8.1)")
          end

          check_name(block, i)
          check_value(block, i, clean)
          name = block.name(i)
          case name
          when "content-length", "transfer-encoding", "host", "authorization", "proxy-authorization",
               "cookie", "connection", "te", "trailer", "upgrade", "keep-alive", "proxy-connection",
               "forwarded", "content-type", "content-encoding", "content-range", "expect"
            raise Error.new("REQUEST-TRAILER-FIELD", "#{name} is forbidden in trailers")
          end
          if name.start_with?("x-forwarded-")
            raise Error.new("REQUEST-TRAILER-FIELD", "#{name} is forbidden in trailers")
          end
          i += 1
        end
      end

      # True for a rule id that makes a request malformed under RFC 9113
      # 8.1.1, and false for a local refusal. A malformed request
      # is then a stream error of type PROTOCOL_ERROR.
      #: (String) -> bool
      def self.malformed?(rule)
        case rule
        when "FIELDS-SINGLETON-REPEATED", "REQUEST-FIELD-UNDERSCORE", "REQUEST-PATH-FORM",
             "REQUEST-CONNECT-PLAIN", "REQUEST-CONTENT-LENGTH", "REQUEST-HOST-MISSING", "REQUEST-AUTHORITY-SYNTAX"
          false
        else
          true
        end
      end

      #: (HPACK::Block, Integer) -> bool
      def self.pseudo?(block, index)
        id = block.name_id(index)
        return id <= FieldName::PROTOCOL if id > 0

        block.name_length(index) > 0 && block.bytes.getbyte(block.name_offset(index)) == 0x3a
      end

      # RFC 9113 8.2.1 and 8.2.2 for the name of a regular field.
      #: (HPACK::Block, Integer) -> void
      def self.check_name(block, index)
        id = block.name_id(index)
        if id > 0
          if id == CONNECTION || id == KEEP_ALIVE || id == PROXY_CONNECTION || id == TRANSFER_ENCODING || id == UPGRADE
            raise Error.new("REQUEST-CONNECTION-FIELD", "connection-specific field #{FieldName::NAMES[id]} (RFC 9113 8.2.2)")
          end
          if id == TE && !block.value_equal?(index, TRAILERS)
            raise Error.new("REQUEST-TE", "te with a value other than trailers (RFC 9113 8.2.2)")
          end
          return
        end

        length = block.name_length(index)
        raise Error.new("REQUEST-FIELD-NAME", "empty field name (RFC 9113 8.2.1)") if length == 0

        bytes = block.bytes
        offset = block.name_offset(index)
        i = 0
        while i < length
          byte = bytes.getbyte(offset + i)
          if byte == 0x5f
            raise Error.new("REQUEST-FIELD-UNDERSCORE", "field name #{block.name(index)} contains an underscore")
          end
          unless lowercase_tchar?(byte)
            raise Error.new("REQUEST-FIELD-NAME", "field name contains byte 0x#{byte.to_s(16)} (RFC 9113 8.2.1)")
          end
          i += 1
        end
      end

      # Lowercase tchar of RFC 9110 5.6.2 (excluding underscore, checked separately).
      #: (Integer) -> bool
      def self.lowercase_tchar?(byte)
        (byte >= 0x61 && byte <= 0x7a) || (byte >= 0x30 && byte <= 0x39) ||
          byte == 0x21 || (byte >= 0x23 && byte <= 0x27) || byte == 0x2a || byte == 0x2b ||
          byte == 0x2d || byte == 0x2e || byte == 0x5e || byte == 0x60 || byte == 0x7c || byte == 0x7e
      end

      # RFC 9113 8.2.1 for a field value.
      #: (HPACK::Block, Integer, ?bool) -> void
      def self.check_value(block, index, clean = false)
        length = block.value_length(index)
        return if length == 0

        bytes = block.bytes
        offset = block.value_offset(index)
        first = bytes.getbyte(offset)
        last = bytes.getbyte(offset + length - 1)
        if first == 0x20 || first == 0x09 || last == 0x20 || last == 0x09
          raise Error.new("REQUEST-FIELD-WHITESPACE", "value of #{block.name(index)} starts or ends with whitespace (RFC 9113 8.2.1)")
        end
        return if clean

        i = 0
        while i < length
          byte = bytes.getbyte(offset + i)
          if (byte < 0x20 && byte != 0x09) || byte == 0x7f
            raise Error.new("REQUEST-FIELD-VALUE", "value of #{block.name(index)} contains byte 0x#{byte.to_s(16)} (RFC 9113 8.2.1)")
          end
          i += 1
        end
      end

      # One decimal number of at most MAX_CONTENT_LENGTH_DIGITS digits.
      #: (HPACK::Block, Integer) -> Integer
      def self.content_length(block, index)
        length = block.value_length(index)
        if length == 0 || length > MAX_CONTENT_LENGTH_DIGITS
          raise Error.new("REQUEST-CONTENT-LENGTH", "content-length is not a decimal number of 1 to #{MAX_CONTENT_LENGTH_DIGITS} digits")
        end

        bytes = block.bytes
        offset = block.value_offset(index)
        value = 0
        i = 0
        while i < length
          byte = bytes.getbyte(offset + i)
          if byte < 0x30 || byte > 0x39
            raise Error.new("REQUEST-CONTENT-LENGTH", "content-length is not a decimal number of 1 to #{MAX_CONTENT_LENGTH_DIGITS} digits")
          end

          value = (value * 10) + byte - 0x30
          i += 1
        end
        value
      end

      # RFC 9113 8.5 and RFC 8441 section 4.
      #: (HPACK::Block, Integer, Integer, Integer, Integer) -> void
      def self.check_connect(block, scheme, authority, path, protocol)
        if protocol < 0
          if scheme >= 0 || path >= 0 || authority < 0
            raise Error.new("REQUEST-CONNECT", "CONNECT with :scheme or :path, or without :authority (RFC 9113 8.5)")
          end

          return
        end
        return if scheme >= 0 && path >= 0 && authority >= 0 && block.value_length(protocol) > 0

        raise Error.new("REQUEST-CONNECT", "extended CONNECT without :scheme, :path, :authority or a :protocol value (RFC 8441 section 4)")
      end

      # Origin-form, or * for OPTIONS (RFC 9113 8.3.1), with no control
      # octets or spaces.
      #: (HPACK::Block, Integer, Integer) -> void
      def self.check_path(block, path, method)
        length = block.value_length(path)
        raise Error.new("REQUEST-PATH-EMPTY", "empty :path (RFC 9113 8.3.1)") if length == 0

        bytes = block.bytes
        offset = block.value_offset(path)
        first = bytes.getbyte(offset)
        if first != 0x2f && !(first == 0x2a && length == 1 && block.value_equal?(method, OPTIONS))
          raise Error.new("REQUEST-PATH-FORM", ":path is not in origin-form")
        end

        i = 0
        while i < length
          byte = bytes.getbyte(offset + i)
          if byte <= 0x20 || byte == 0x23 || byte >= 0x7f
            raise Error.new("REQUEST-PATH-FORM", ":path contains byte 0x#{byte.to_s(16)}")
          end
          i += 1
        end
      end

      # The value of :authority or of host: a registered name, an IPv4
      # address or an IPv6 address in brackets, and an optional port.
      #: (HPACK::Block, Integer) -> void
      def self.check_authority(block, authority)
        bytes = block.bytes
        offset = block.value_offset(authority)
        check_authority_bytes(bytes, offset, offset + block.value_length(authority))
      end

      #: (String, Integer, Integer) -> void
      def self.check_authority_bytes(bytes, offset, stop)
        i = offset
        while i < stop
          if bytes.getbyte(i) == 0x40
            raise Error.new("REQUEST-AUTHORITY-USERINFO", ":authority contains userinfo (RFC 9113 8.3.1)")
          end
          i += 1
        end
        position = offset
        if position < stop && bytes.getbyte(position) == 0x5b
          close = position + 1
          close += 1 while close < stop && bytes.getbyte(close) != 0x5d
          unless close < stop && FieldValue::Address.ipv6?(bytes, position + 1, close - position - 1)
            raise Error.new("REQUEST-AUTHORITY-SYNTAX", "the host is not an IPv6 address in brackets (RFC 3986 3.2.2)")
          end

          position = close + 1
        else
          position += 1 while position < stop && host_byte?(bytes.getbyte(position))
          if position == offset
            raise Error.new("REQUEST-AUTHORITY-SYNTAX", "the host is empty or starts with a byte outside a registered name")
          end
        end
        return if position == stop
        if bytes.getbyte(position) != 0x3a
          raise Error.new("REQUEST-AUTHORITY-SYNTAX", "the host has a byte outside a registered name (RFC 3986 3.2.2)")
        end

        position += 1
        digits = position
        port = 0
        while position < stop && bytes.getbyte(position) >= 0x30 && bytes.getbyte(position) <= 0x39 && position - digits < 5
          port = (port * 10) + bytes.getbyte(position) - 0x30
          position += 1
        end
        return if position == stop && position > digits && port <= 65_535

        raise Error.new("REQUEST-AUTHORITY-SYNTAX", "the port is not 1 to 5 digits up to 65535")
      end

      # A letter, a digit, "-", "." or "_".
      #: (Integer) -> bool
      def self.host_byte?(byte)
        (byte >= 0x30 && byte <= 0x39) || (byte >= 0x41 && byte <= 0x5a) || (byte >= 0x61 && byte <= 0x7a) ||
          byte == 0x2d || byte == 0x2e || byte == 0x5f
      end

      #: (HPACK::Block, Integer, Integer, Integer) -> bool
      def self.same_authority?(block, host, authority, scheme)
        left = block.value(host)
        right = block.value(authority)
        if scheme >= 0 && left.bytesize != right.bytesize
          port = block.value_equal?(scheme, "https".freeze) ? ":443".freeze : ":80".freeze
          left = left.delete_suffix(port)
          right = right.delete_suffix(port)
        end
        Fields.lowercase(left) == Fields.lowercase(right)
      end
    end
  end
end
