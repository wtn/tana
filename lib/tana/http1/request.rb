require "tana/error"
require "tana/http2/field_name"
require "tana/http2/hpack/block"
require "tana/http2/request_fields"

module Tana
  module HTTP1
    # Strict RFC 9112 HTTP/1.1 and HTTP/1.0 request head parser, with
    # RFC 6455 WebSocket upgrade support. Produces a Tana::HTTP2::HPACK::Block
    # ready for Tana::HTTP2::RequestFields.check.
    class Request
      MAX_LENGTH = 16_384
      BULK_SCAN = RUBY_ENGINE == "ruby"
      HEAD_END = "\r\n\r\n".freeze
      CR = "\r".freeze
      LF = "\n".freeze
      MAX_FIELDS = 100
      MAX_METHOD_LENGTH = 32
      MAX_CONTENT_LENGTH_DIGITS = 18

      HTTP_1_1 = "HTTP/1.1".freeze
      HTTP_1_0 = "HTTP/1.0".freeze
      VERSION_1_1 = " HTTP/1.1".freeze
      VERSION_1_0 = " HTTP/1.0".freeze
      GET = "GET".freeze
      OPTIONS = "OPTIONS".freeze
      CONNECT = "CONNECT".freeze
      WEBSOCKET = "websocket".freeze
      UPGRADE = "upgrade".freeze
      KEEP_ALIVE = "keep-alive".freeze
      CLOSE = "close".freeze
      CHUNKED = "chunked".freeze
      CONTINUE_100 = "100-continue".freeze
      TRAILERS = "trailers".freeze
      SPACE = " ".freeze
      COLON = ":".freeze
      # Control bytes other than HTAB, CR and LF. line_end checks CR and LF.
      CONTROLS = "\x00-\x08\x0b\x0c\x0e-\x1f\x7f".freeze
      EMPTY = "".freeze

      HOST_ID = HTTP2::FieldName::HOST
      CONTENT_LENGTH_ID = HTTP2::FieldName::CONTENT_LENGTH
      EXPECT_ID = HTTP2::FieldName::EXPECT
      CONNECTION_ID = HTTP2::FieldName.id("connection")
      KEEP_ALIVE_ID = HTTP2::FieldName.id("keep-alive")
      PROXY_CONNECTION_ID = HTTP2::FieldName.id("proxy-connection")
      TRANSFER_ENCODING_ID = HTTP2::FieldName.id("transfer-encoding")
      UPGRADE_ID = HTTP2::FieldName.id("upgrade")
      KEY_ID = HTTP2::FieldName.id("sec-websocket-key")
      TE_ID = HTTP2::FieldName.id("te")

      attr_reader :block #: HTTP2::HPACK::Block
      attr_reader :version #: String
      # Parsed content-length (>= 0), or -1 when chunked.
      attr_reader :content_length #: Integer
      attr_reader :websocket_key #: String

      #: (?bool) -> void
      def initialize(upgrade_only = false)
        @upgrade_only = upgrade_only
        @block = HTTP2::HPACK::Block.new
        @version = HTTP_1_1
        @content_length = 0
        @chunked = false
        @keep_alive = false
        @expect_continue = false
        @websocket = false
        @websocket_key = EMPTY
        @ids = []
        @names = []
        @name_lengths = []
        @values = []
        @value_lengths = []
      end

      #: () -> bool
      def chunked?
        @chunked
      end

      #: () -> bool
      def keep_alive?
        @keep_alive
      end

      #: () -> bool
      def expect_continue?
        @expect_continue
      end

      #: () -> bool
      def websocket?
        @websocket
      end

      # Length of the head in buffer including the trailing CRLFCRLF, or 0
      # while incomplete. Raises HTTP1-HEAD-LENGTH above max_length bytes.
      #: (String, ?Integer, ?Integer) -> Integer
      def self.size(buffer, max_length = MAX_LENGTH, scanned = 0)
        start = scanned > 3 ? scanned - 3 : 0
        position = buffer.byteindex(HEAD_END, start)
        return position + 4 if position && position + 4 <= max_length

        raise Error.new("HTTP1-HEAD-LENGTH", "http1: a request head above #{max_length} bytes") if buffer.bytesize > max_length

        0
      end

      # The parser has checked the method, target, field values and framing.
      # With Host it emits method, scheme, authority and path in that order.
      #: (String, Integer, String, Integer, String) -> Fields
      def parse_fields(buffer, length, scheme, max_length, health_path)
        parse(buffer, length, scheme, max_length)
        fields = Fields.new(@block)
        if @websocket || @block.name_id(2) != HTTP2::FieldName::AUTHORITY || @block.value_equal?(0, CONNECT)
          HTTP2::RequestFields.check(fields, health_path)
        else
          fields.check
          i = 4
          while i < @block.count
            HTTP2::RequestFields.check_name(@block, i)
            i += 1
          end
          HTTP2::RequestFields.check_scheme(@block, 1)
          HTTP2::RequestFields.check_authority(@block, 2)
        end
        fields
      end

      # Parses length bytes of buffer ending in CRLFCRLF into @block
      # (or into the supplied block, which is cleared first).
      #: (String, Integer, String, ?Integer, ?HTTP2::HPACK::Block?) -> void
      def parse(buffer, length, scheme, max_length = MAX_LENGTH, block = nil)
        raise Error.new("HTTP1-HEAD-LENGTH", "http1: a request head above #{max_length} bytes") if length > max_length

        line_finish = line_end(buffer, 0, length)
        method_end = parse_method(buffer, line_finish)
        version_start = parse_version(buffer, method_end + 1, line_finish)
        if @upgrade_only && !slice_equal?(buffer, 0, method_end, GET)
          raise Error.new("HTTP1-METHOD", "http1: the method of a WebSocket request is GET")
        end
        if @upgrade_only && @version != HTTP_1_1
          raise Error.new("HTTP1-VERSION", "http1: WebSocket upgrade requires HTTP/1.1")
        end
        target_start = method_end + 1
        target_length = version_start - target_start
        check_target(buffer, target_start, version_start, method_end)

        ids = @ids
        names = @names
        name_lengths = @name_lengths
        values = @values
        value_lengths = @value_lengths
        ids.clear
        names.clear
        name_lengths.clear
        values.clear
        value_lengths.clear

        # CRuby checks the values of the head in one pass over a copy that
        # also becomes the storage of the block.
        head = nil
        clean = false
        if BULK_SCAN && block.nil?
          head = EMPTY.b
          head.bytesplice(0, 0, buffer, 0, length)
          head.force_encoding(Encoding::BINARY)
          clean = head.count(CONTROLS) == 0
        end

        host_offset = -1
        host_length = 0
        key_offset = -1
        key_length = 0
        content_length = -1
        has_cl = false
        has_te = false
        upgrade_ws = false
        conn_upgrade = false
        conn_close = false
        conn_keep_alive = false
        expect_continue = false

        position = line_finish + 2
        while position < length - 2
          finish = line_end(buffer, position, length)
          if BULK_SCAN
            colon = buffer.byteindex(COLON, position) || finish
            id = colon < finish ? HTTP2::FieldName.lookup_ci(buffer, position, colon - position) : 0
            colon = field_name(buffer, position, finish) if id == 0
          else
            colon = field_name(buffer, position, finish)
            id = HTTP2::FieldName.lookup_ci(buffer, position, colon - position)
          end
          name_len = colon - position
          start = colon + 1
          start += 1 while start < finish && ows?(buffer.getbyte(start))
          stop = finish
          stop -= 1 while stop > start && ows?(buffer.getbyte(stop - 1))
          val_len = stop - start
          field_value(buffer, start, stop) unless clean

          ids << id
          names << position
          name_lengths << name_len
          values << start
          value_lengths << val_len
          raise Error.new("HTTP1-FIELDS", "http1: more than #{MAX_FIELDS} field lines") if names.length > MAX_FIELDS

          if id == HOST_ID
            raise Error.new("HTTP1-HOST", "http1: two Host fields") if host_offset >= 0
            raise Error.new("HTTP1-HOST", "http1: empty Host field") if val_len == 0

            host_offset = start
            host_length = val_len
          elsif id == CONTENT_LENGTH_ID
            raise Error.new("HTTP1-CONTENT-LENGTH", "http1: two Content-Length fields") if has_cl

            has_cl = true
            content_length = parse_content_length(buffer, start, val_len)
          elsif id == TRANSFER_ENCODING_ID
            raise Error.new("HTTP1-TRANSFER-ENCODING", "http1: two Transfer-Encoding fields") if has_te
            raise Error.new("HTTP1-TRANSFER-ENCODING", "http1: Transfer-Encoding in HTTP/1.0") if @version == HTTP_1_0
            unless slice_casecmp?(buffer, start, val_len, CHUNKED)
              raise Error.new("HTTP1-TRANSFER-ENCODING", "http1: unsupported Transfer-Encoding")
            end

            has_te = true
          elsif id == CONNECTION_ID
            conn_close = true if slice_token?(buffer, start, stop, CLOSE)
            conn_keep_alive = true if slice_token?(buffer, start, stop, KEEP_ALIVE)
            conn_upgrade = true if slice_token?(buffer, start, stop, UPGRADE)
          elsif id == UPGRADE_ID
            upgrade_ws = true if slice_token?(buffer, start, stop, WEBSOCKET)
          elsif id == KEY_ID
            raise Error.new("HTTP1-WEBSOCKET-KEY", "http1: two Sec-WebSocket-Key fields") if key_offset >= 0

            key_offset = start
            key_length = val_len
          elsif id == EXPECT_ID
            unless slice_casecmp?(buffer, start, val_len, CONTINUE_100)
              raise Error.new("HTTP1-EXPECT", "http1: unsupported Expect value")
            end

            expect_continue = true
          end

          position = finish + 2
        end

        raise Error.new("HTTP1-CL-TE", "http1: both Content-Length and Transfer-Encoding") if has_cl && has_te
        raise Error.new("HTTP1-HOST", "http1: no Host field") if @version == HTTP_1_1 && host_offset < 0

        websocket = false
        if upgrade_ws && conn_upgrade
          raise Error.new("HTTP1-VERSION", "http1: WebSocket upgrade requires HTTP/1.1") unless @version == HTTP_1_1
          raise Error.new("HTTP1-METHOD", "http1: the method of a WebSocket request is GET") unless slice_equal?(buffer, 0, method_end, GET)
          raise Error.new("HTTP1-BODY", "http1: body header in a WebSocket request") if has_cl || has_te
          raise Error.new("HTTP1-WEBSOCKET-KEY", "http1: Sec-WebSocket-Key is not 16 bytes in base64") if key_offset < 0 || !key_slice?(buffer, key_offset, key_length)

          websocket = true
        end

        @websocket = websocket
        @websocket_key = websocket ? buffer.byteslice(key_offset, key_length) : EMPTY
        @chunked = has_te
        @content_length = has_te ? -1 : (has_cl ? content_length : 0)
        @expect_continue = expect_continue && @version == HTTP_1_1
        @keep_alive =
          if websocket || conn_close
            false
          elsif @version == HTTP_1_1
            true
          else
            conn_keep_alive
          end

        # RequestFields.check scans the bytes of a WebSocket block, which
        # then hold the fields alone.
        stored = !head.nil? && !websocket
        if stored
          block = HTTP2::HPACK::Block.new(0, head)
        elsif block.nil?
          # Avoid String.new's keyword hashes on small request heads.
          block = HTTP2::HPACK::Block.new(length > 256 ? length : 0)
        else
          block.clear
        end
        @block = block

        if websocket
          block.add_known(HTTP2::FieldName::METHOD, CONNECT)
          block.add_known(HTTP2::FieldName::SCHEME, scheme)
          block.add_slice(HTTP2::FieldName::AUTHORITY, buffer, 0, HTTP2::FieldName::NAMES[HTTP2::FieldName::AUTHORITY].bytesize, host_offset, host_length) if host_offset >= 0
          block.add_slice(HTTP2::FieldName::PATH, buffer, 0, HTTP2::FieldName::NAMES[HTTP2::FieldName::PATH].bytesize, target_start, target_length)
          block.add_known(HTTP2::FieldName::PROTOCOL, WEBSOCKET)
        elsif stored
          block.add_stored(HTTP2::FieldName::METHOD, 0, HTTP2::FieldName::NAMES[HTTP2::FieldName::METHOD].bytesize, 0, method_end)
          block.add_known(HTTP2::FieldName::SCHEME, scheme)
          block.add_stored(HTTP2::FieldName::AUTHORITY, 0, HTTP2::FieldName::NAMES[HTTP2::FieldName::AUTHORITY].bytesize, host_offset, host_length) if host_offset >= 0
          block.add_stored(HTTP2::FieldName::PATH, 0, HTTP2::FieldName::NAMES[HTTP2::FieldName::PATH].bytesize, target_start, target_length)
        else
          block.add_slice(HTTP2::FieldName::METHOD, buffer, 0, HTTP2::FieldName::NAMES[HTTP2::FieldName::METHOD].bytesize, 0, method_end)
          block.add_known(HTTP2::FieldName::SCHEME, scheme)
          block.add_slice(HTTP2::FieldName::AUTHORITY, buffer, 0, HTTP2::FieldName::NAMES[HTTP2::FieldName::AUTHORITY].bytesize, host_offset, host_length) if host_offset >= 0
          block.add_slice(HTTP2::FieldName::PATH, buffer, 0, HTTP2::FieldName::NAMES[HTTP2::FieldName::PATH].bytesize, target_start, target_length)
        end

        i = 0
        count = ids.length
        while i < count
          id = ids[i]
          unless id == HOST_ID || id == CONNECTION_ID || id == KEEP_ALIVE_ID || id == PROXY_CONNECTION_ID ||
                 id == TRANSFER_ENCODING_ID || id == UPGRADE_ID || (websocket && id == KEY_ID)
            val_off = values[i]
            val_len = value_lengths[i]
            if id == TE_ID
              block.add_known(id, TRAILERS) if slice_casecmp?(buffer, val_off, val_len, TRAILERS)
            elsif stored
              block.add_stored(id, names[i], name_lengths[i], val_off, val_len)
            else
              block.add_slice(id, buffer, names[i], name_lengths[i], val_off, val_len)
            end
          end
          i += 1
        end
        nil
      end

      private

      #: (String, Integer, Integer) -> Integer
      def line_end(buffer, offset, length)
        cr = buffer.byteindex(CR, offset)
        lf = buffer.byteindex(LF, offset)
        if cr && cr < length && (!lf || cr < lf)
          return cr if lf == cr + 1 && lf < length

          raise Error.new("HTTP1-LINE-END", "http1: a CR with no LF")
        end
        raise Error.new("HTTP1-LINE-END", "http1: an LF with no CR") if lf && lf < length

        raise Error.new("HTTP1-LINE-END", "http1: a line with no CRLF")
      end

      #: (String, Integer) -> Integer
      def parse_method(buffer, finish)
        position = 0
        while position < finish
          byte = buffer.getbyte(position)
          break if byte == 0x20
          raise Error.new("HTTP1-REQUEST-LINE", "http1: invalid byte in method") unless tchar?(byte)

          position += 1
        end
        if position == 0 || position >= finish || position > MAX_METHOD_LENGTH
          raise Error.new("HTTP1-REQUEST-LINE", "http1: invalid request line")
        end

        position
      end

      #: (String, Integer, Integer) -> Integer
      def parse_version(buffer, start, finish)
        stop = finish - VERSION_1_1.bytesize
        if stop > start
          if slice_equal?(buffer, stop, VERSION_1_1.bytesize, VERSION_1_1)
            @version = HTTP_1_1
            return stop
          elsif slice_equal?(buffer, stop, VERSION_1_0.bytesize, VERSION_1_0)
            @version = HTTP_1_0
            return stop
          end
        end
        second = buffer.byteindex(SPACE, start)
        third = second.nil? ? nil : buffer.byteindex(SPACE, second + 1)
        if second.nil? || second >= finish || (!third.nil? && third < finish)
          raise Error.new("HTTP1-REQUEST-LINE", "http1: the request line is not method, target and version")
        end

        raise Error.new("HTTP1-VERSION", "http1: unsupported HTTP version")
      end

      #: (String, Integer, Integer, Integer) -> void
      def check_target(buffer, start, stop, method_end)
        raise Error.new(@upgrade_only ? "HTTP1-TARGET" : "HTTP1-REQUEST-LINE", "http1: empty request target") if stop <= start

        position = start
        while position < stop
          byte = buffer.getbyte(position)
          if byte <= 0x20 || byte == 0x23 || byte >= 0x7f
            raise Error.new("HTTP1-REQUEST-LINE", "http1: space in request target") if byte == 0x20 && !@upgrade_only

            raise Error.new("HTTP1-TARGET", "http1: a byte outside a request target")
          end
          position += 1
        end
        first = buffer.getbyte(start)
        unless first == 0x2f || (first == 0x2a && stop - start == 1 && slice_equal?(buffer, 0, method_end, OPTIONS))
          raise Error.new("HTTP1-TARGET", "http1: the target is not in origin-form")
        end
        nil
      end

      #: (String, Integer, Integer) -> Integer
      def field_name(buffer, offset, finish)
        position = offset
        while position < finish
          byte = buffer.getbyte(position)
          break if byte == 0x3a
          raise Error.new("HTTP1-FIELD-NAME", "http1: a byte outside a field name, or a line folded onto the next") unless tchar?(byte)

          position += 1
        end
        raise Error.new("HTTP1-FIELD-NAME", "http1: a field line with no name or no colon") if position == offset || position == finish

        position
      end

      #: (String, Integer, Integer) -> void
      def field_value(buffer, start, stop)
        position = start
        while position < stop
          byte = buffer.getbyte(position)
          raise Error.new("HTTP1-FIELD-VALUE", "http1: a control byte in a field value") if (byte < 0x20 && byte != 0x09) || byte == 0x7f

          position += 1
        end
        nil
      end

      #: (String, Integer, Integer) -> Integer
      def parse_content_length(buffer, offset, length)
        if length == 0 || length > MAX_CONTENT_LENGTH_DIGITS
          raise Error.new("HTTP1-CONTENT-LENGTH", "http1: invalid Content-Length")
        end

        total = 0
        i = 0
        while i < length
          byte = buffer.getbyte(offset + i)
          raise Error.new("HTTP1-CONTENT-LENGTH", "http1: invalid Content-Length") if byte < 0x30 || byte > 0x39

          total = (total * 10) + (byte - 0x30)
          i += 1
        end
        total
      end

      #: (String, Integer, Integer, String) -> bool
      def slice_equal?(buffer, offset, length, target)
        return false unless length == target.bytesize

        i = 0
        while i < length
          return false if buffer.getbyte(offset + i) != target.getbyte(i)

          i += 1
        end
        true
      end

      #: (String, Integer, Integer, String) -> bool
      def slice_casecmp?(buffer, offset, length, lower_target)
        return false unless length == lower_target.bytesize

        i = 0
        while i < length
          byte = buffer.getbyte(offset + i)
          byte += 0x20 if byte >= 0x41 && byte <= 0x5a
          return false if byte != lower_target.getbyte(i)

          i += 1
        end
        true
      end

      #: (Integer) -> bool
      def ows?(byte)
        byte == 0x20 || byte == 0x09
      end

      #: (Integer) -> bool
      def tchar?(byte)
        return true if (byte >= 0x30 && byte <= 0x39) || (byte >= 0x41 && byte <= 0x5a) || (byte >= 0x61 && byte <= 0x7a)

        byte == 0x21 || (byte >= 0x23 && byte <= 0x27) || byte == 0x2a || byte == 0x2b || byte == 0x2d || byte == 0x2e ||
          byte == 0x5e || byte == 0x5f || byte == 0x60 || byte == 0x7c || byte == 0x7e
      end

      #: (String, Integer, Integer, String) -> bool
      def slice_token?(buffer, start, stop, lower_token)
        position = start
        while position <= stop
          comma = position
          comma += 1 while comma < stop && buffer.getbyte(comma) != 0x2c
          seg_start = position
          seg_start += 1 while seg_start < comma && ows?(buffer.getbyte(seg_start))
          seg_stop = comma
          seg_stop -= 1 while seg_stop > seg_start && ows?(buffer.getbyte(seg_stop - 1))
          return true if slice_casecmp?(buffer, seg_start, seg_stop - seg_start, lower_token)

          position = comma + 1
        end
        false
      end

      #: (String, Integer, Integer) -> bool
      def key_slice?(buffer, offset, length)
        return false unless length == 24 && buffer.getbyte(offset + 22) == 0x3d && buffer.getbyte(offset + 23) == 0x3d

        position = 0
        while position < 22
          byte = buffer.getbyte(offset + position)
          digit = (byte >= 0x30 && byte <= 0x39) || (byte >= 0x41 && byte <= 0x5a) || (byte >= 0x61 && byte <= 0x7a) || byte == 0x2b || byte == 0x2f
          return false unless digit

          position += 1
        end
        true
      end
    end
  end
end
