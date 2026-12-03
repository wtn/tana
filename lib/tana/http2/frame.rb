require "tana/error"

module Tana
  module HTTP2
    # HTTP/2 frames (RFC 9113 sections 4 and 6). A frame is read in place
    # from a BINARY String: the functions take the buffer and the position
    # of the frame header. A frame is written by appending to a BINARY
    # String.
    module Frame
      HEADER_SIZE = 9
      PREFACE = "PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n".b.freeze

      DATA = 0x0
      HEADERS = 0x1
      PRIORITY = 0x2
      RST_STREAM = 0x3
      SETTINGS = 0x4
      PUSH_PROMISE = 0x5
      PING = 0x6
      GOAWAY = 0x7
      WINDOW_UPDATE = 0x8
      CONTINUATION = 0x9

      FLAG_ACK = 0x1
      FLAG_END_STREAM = 0x1
      FLAG_END_HEADERS = 0x4
      FLAG_PADDED = 0x8
      FLAG_PRIORITY = 0x20

      NO_ERROR = 0x0
      PROTOCOL_ERROR = 0x1
      INTERNAL_ERROR = 0x2
      FLOW_CONTROL_ERROR = 0x3
      SETTINGS_TIMEOUT = 0x4
      STREAM_CLOSED = 0x5
      FRAME_SIZE_ERROR = 0x6
      REFUSED_STREAM = 0x7
      CANCEL = 0x8
      COMPRESSION_ERROR = 0x9
      CONNECT_ERROR = 0xa
      ENHANCE_YOUR_CALM = 0xb
      INADEQUATE_SECURITY = 0xc
      HTTP_1_1_REQUIRED = 0xd

      SETTINGS_HEADER_TABLE_SIZE = 0x1
      SETTINGS_ENABLE_PUSH = 0x2
      SETTINGS_MAX_CONCURRENT_STREAMS = 0x3
      SETTINGS_INITIAL_WINDOW_SIZE = 0x4
      SETTINGS_MAX_FRAME_SIZE = 0x5
      SETTINGS_MAX_HEADER_LIST_SIZE = 0x6
      SETTINGS_ENABLE_CONNECT_PROTOCOL = 0x8
      SETTINGS_NO_RFC7540_PRIORITIES = 0x9

      TYPE_NAMES = [
        "DATA", "HEADERS", "PRIORITY", "RST_STREAM", "SETTINGS", "PUSH_PROMISE", "PING", "GOAWAY", "WINDOW_UPDATE",
        "CONTINUATION",
      ].each { |name| name.freeze }.freeze

      DEFAULT_WINDOW_SIZE = 65_535
      MAX_WINDOW_SIZE = 0x7fffffff
      MIN_FRAME_SIZE = 16_384
      MAX_FRAME_SIZE = 0xffffff
      MAX_STREAM_ID = 0x7fffffff

      # The size of the frame at position, header included, when buffer
      # has the whole frame, or 0 when buffer ends before the end of the
      # frame.
      #: (String, Integer, Integer) -> Integer
      def self.size(buffer, position, max_frame_size)
        return 0 if buffer.bytesize - position < HEADER_SIZE

        length = length(buffer, position)
        if length > max_frame_size
          raise Error.new("FRAME-SIZE-LIMIT", "frame length #{length} is above SETTINGS_MAX_FRAME_SIZE #{max_frame_size} (RFC 9113 4.2)")
        end
        return 0 if buffer.bytesize - position < HEADER_SIZE + length

        HEADER_SIZE + length
      end

      #: (String, Integer) -> Integer
      def self.length(buffer, position)
        (buffer.getbyte(position) << 16) | (buffer.getbyte(position + 1) << 8) | buffer.getbyte(position + 2)
      end

      #: (String, Integer) -> Integer
      def self.type(buffer, position)
        buffer.getbyte(position + 3)
      end

      #: (String, Integer) -> Integer
      def self.flags(buffer, position)
        buffer.getbyte(position + 4)
      end

      #: (String, Integer) -> Integer
      def self.stream_id(buffer, position)
        uint31(buffer, position + 5)
      end

      #: (String, Integer) -> Integer
      def self.uint32(buffer, offset)
        (buffer.getbyte(offset) << 24) | (buffer.getbyte(offset + 1) << 16) |
          (buffer.getbyte(offset + 2) << 8) | buffer.getbyte(offset + 3)
      end

      #: (String, Integer) -> Integer
      def self.uint31(buffer, offset)
        uint32(buffer, offset) & MAX_STREAM_ID
      end

      # Checks the stream id and the length of a whole frame against its
      # type (RFC 9113 section 6). A frame of another type passes.
      #: (String, Integer) -> void
      def self.check(buffer, position)
        length = length(buffer, position)
        type = type(buffer, position)
        flags = flags(buffer, position)
        stream_id = stream_id(buffer, position)
        case type
        when DATA
          check_stream(stream_id, type)
          check_padding(buffer, position, length, flags, 0)
        when HEADERS
          check_stream(stream_id, type)
          check_padding(buffer, position, length, flags, (flags & FLAG_PRIORITY) == 0 ? 0 : 5)
        when PRIORITY
          check_stream(stream_id, type)
          raise Error.new("FRAME-PRIORITY-SIZE", "PRIORITY frame length #{length} is not 5 (RFC 9113 6.3)") if length != 5
        when RST_STREAM
          check_stream(stream_id, type)
          raise Error.new("FRAME-RST-STREAM-SIZE", "RST_STREAM frame length #{length} is not 4 (RFC 9113 6.4)") if length != 4
        when SETTINGS
          check_connection(stream_id, type)
          if (flags & FLAG_ACK) != 0
            raise Error.new("FRAME-SETTINGS-ACK-SIZE", "SETTINGS acknowledgement with a payload (RFC 9113 6.5)") if length != 0
          elsif length % 6 != 0
            raise Error.new("FRAME-SETTINGS-SIZE", "SETTINGS frame length #{length} is not a multiple of 6 (RFC 9113 6.5)")
          end
        when PUSH_PROMISE
          check_stream(stream_id, type)
          check_padding(buffer, position, length, flags, 4)
        when PING
          check_connection(stream_id, type)
          raise Error.new("FRAME-PING-SIZE", "PING frame length #{length} is not 8 (RFC 9113 6.7)") if length != 8
        when GOAWAY
          check_connection(stream_id, type)
          raise Error.new("FRAME-GOAWAY-SIZE", "GOAWAY frame length #{length} is below 8 (RFC 9113 6.8)") if length < 8
        when WINDOW_UPDATE
          if length != 4
            raise Error.new("FRAME-WINDOW-UPDATE-SIZE", "WINDOW_UPDATE frame length #{length} is not 4 (RFC 9113 6.9)")
          end
          if uint31(buffer, position + HEADER_SIZE) == 0
            raise Error.new("FRAME-WINDOW-UPDATE-ZERO", "WINDOW_UPDATE with an increment of 0 (RFC 9113 6.9)")
          end
        when CONTINUATION
          check_stream(stream_id, type)
        end
      end

      # The offset in buffer of the content of a DATA, HEADERS or
      # PUSH_PROMISE frame that passed check: the data or the field block
      # fragment, after the Pad Length, priority and Promised Stream ID
      # fields.
      #: (String, Integer) -> Integer
      def self.content_offset(buffer, position)
        position + HEADER_SIZE + prefix_size(buffer, position)
      end

      # The length of the content, with the padding left out.
      #: (String, Integer) -> Integer
      def self.content_length(buffer, position)
        length = length(buffer, position) - prefix_size(buffer, position)
        length -= buffer.getbyte(position + HEADER_SIZE) if (flags(buffer, position) & FLAG_PADDED) != 0
        length
      end

      # The stream dependency of a PRIORITY frame, or of a HEADERS frame
      # with the PRIORITY flag, that passed check. 0 for another frame.
      #: (String, Integer) -> Integer
      def self.dependency(buffer, position)
        type = type(buffer, position)
        return uint31(buffer, position + HEADER_SIZE) if type == PRIORITY

        flags = flags(buffer, position)
        return 0 if type != HEADERS || (flags & FLAG_PRIORITY) == 0

        uint31(buffer, position + HEADER_SIZE + ((flags & FLAG_PADDED) == 0 ? 0 : 1))
      end

      # The count of settings in a SETTINGS frame that passed check.
      #: (String, Integer) -> Integer
      def self.setting_count(buffer, position)
        length(buffer, position) / 6
      end

      #: (String, Integer, Integer) -> Integer
      def self.setting_id(buffer, position, index)
        offset = position + HEADER_SIZE + (index * 6)
        (buffer.getbyte(offset) << 8) | buffer.getbyte(offset + 1)
      end

      #: (String, Integer, Integer) -> Integer
      def self.setting_value(buffer, position, index)
        uint32(buffer, position + HEADER_SIZE + (index * 6) + 2)
      end

      # Checks the value of a setting (RFC 9113 6.5.2, RFC 9218 2.1). A setting with
      # another id passes.
      #: (Integer, Integer) -> void
      def self.check_setting(id, value)
        case id
        when SETTINGS_ENABLE_PUSH
          if value > 1
            raise Error.new("SETTINGS-ENABLE-PUSH", "SETTINGS_ENABLE_PUSH #{value} is not 0 or 1 (RFC 9113 6.5.2)")
          end
        when SETTINGS_INITIAL_WINDOW_SIZE
          if value > MAX_WINDOW_SIZE
            raise Error.new("SETTINGS-INITIAL-WINDOW-SIZE", "SETTINGS_INITIAL_WINDOW_SIZE #{value} is above 2**31-1 (RFC 9113 6.5.2)")
          end
        when SETTINGS_NO_RFC7540_PRIORITIES
          if value > 1
            raise Error.new("SETTINGS-NO-RFC7540-PRIORITIES", "SETTINGS_NO_RFC7540_PRIORITIES #{value} is not 0 or 1 (RFC 9218 2.1)")
          end
        when SETTINGS_MAX_FRAME_SIZE
          if value < MIN_FRAME_SIZE || value > MAX_FRAME_SIZE
            raise Error.new("SETTINGS-MAX-FRAME-SIZE", "SETTINGS_MAX_FRAME_SIZE #{value} is outside 2**14 to 2**24-1 (RFC 9113 6.5.2)")
          end
        end
      end

      # The error code of RFC 9113 section 7 for a rule id of check, size
      # or check_setting.
      #: (String) -> Integer
      def self.error_code(rule)
        case rule
        when "FRAME-STREAM-ZERO", "FRAME-STREAM-NONZERO", "FRAME-PADDING", "FRAME-WINDOW-UPDATE-ZERO",
             "SETTINGS-ENABLE-PUSH", "SETTINGS-MAX-FRAME-SIZE", "SETTINGS-NO-RFC7540-PRIORITIES"
          PROTOCOL_ERROR
        when "SETTINGS-INITIAL-WINDOW-SIZE"
          FLOW_CONTROL_ERROR
        else
          FRAME_SIZE_ERROR
        end
      end

      # True when the rule is a stream error for a frame on stream_id, and
      # false when the rule is a connection error.
      #: (String, Integer) -> bool
      def self.stream_error?(rule, stream_id)
        rule == "FRAME-PRIORITY-SIZE" || (rule == "FRAME-WINDOW-UPDATE-ZERO" && stream_id != 0)
      end

      #: (String, Integer, Integer, Integer, Integer) -> void
      def self.write_header(out, length, type, flags, stream_id)
        out << ((length >> 16) & 0xff) << ((length >> 8) & 0xff) << (length & 0xff) << type << flags
        write_uint32(out, stream_id & MAX_STREAM_ID)
      end

      #: (String, Integer) -> void
      def self.write_uint32(out, value)
        out << ((value >> 24) & 0xff) << ((value >> 16) & 0xff) << ((value >> 8) & 0xff) << (value & 0xff)
      end

      # One DATA frame with bytes[offset, length].
      #: (String, Integer, String, Integer, Integer, bool) -> void
      def self.write_data(out, stream_id, bytes, offset, length, end_stream)
        write_header(out, length, DATA, end_stream ? FLAG_END_STREAM : 0, stream_id)
        append(out, bytes, offset, length)
      end

      # A HEADERS frame with the field block, followed by CONTINUATION
      # frames when the field block is longer than max_frame_size.
      #: (String, Integer, String, bool, Integer) -> void
      def self.write_headers(out, stream_id, block, end_stream, max_frame_size)
        total = block.bytesize
        length = total < max_frame_size ? total : max_frame_size
        flags = end_stream ? FLAG_END_STREAM : 0
        flags |= FLAG_END_HEADERS if length == total
        write_header(out, length, HEADERS, flags, stream_id)
        append(out, block, 0, length)
        offset = length
        while offset < total
          length = total - offset
          length = max_frame_size if length > max_frame_size
          write_header(out, length, CONTINUATION, offset + length == total ? FLAG_END_HEADERS : 0, stream_id)
          append(out, block, offset, length)
          offset += length
        end
      end

      #: (String, Integer, Integer) -> void
      def self.write_rst_stream(out, stream_id, code)
        write_header(out, 4, RST_STREAM, 0, stream_id)
        write_uint32(out, code)
      end

      # The header of a SETTINGS frame with count settings. One call of
      # write_setting per setting follows.
      #: (String, Integer) -> void
      def self.write_settings(out, count)
        write_header(out, count * 6, SETTINGS, 0, 0)
      end

      #: (String, Integer, Integer) -> void
      def self.write_setting(out, id, value)
        out << ((id >> 8) & 0xff) << (id & 0xff)
        write_uint32(out, value)
      end

      #: (String) -> void
      def self.write_settings_ack(out)
        write_header(out, 0, SETTINGS, FLAG_ACK, 0)
      end

      # A PING frame with the 8 bytes at opaque[offset].
      #: (String, bool, String, Integer) -> void
      def self.write_ping(out, ack, opaque, offset)
        write_header(out, 8, PING, ack ? FLAG_ACK : 0, 0)
        append(out, opaque, offset, 8)
      end

      #: (String, Integer, Integer, String) -> void
      def self.write_goaway(out, last_stream_id, code, debug)
        write_header(out, 8 + debug.bytesize, GOAWAY, 0, 0)
        write_uint32(out, last_stream_id & MAX_STREAM_ID)
        write_uint32(out, code)
        out.append_as_bytes(debug)
      end

      #: (String, Integer, Integer) -> void
      def self.write_window_update(out, stream_id, increment)
        write_header(out, 4, WINDOW_UPDATE, 0, stream_id)
        write_uint32(out, increment & MAX_WINDOW_SIZE)
      end

      #: (String, String, Integer, Integer) -> void
      def self.append(out, bytes, offset, length)
        if offset == 0 && length == bytes.bytesize
          out.append_as_bytes(bytes)
        elsif bytes.encoding == Encoding::BINARY
          out.bytesplice(out.bytesize, 0, bytes, offset, length)
        else
          out.append_as_bytes(bytes.byteslice(offset, length))
        end
      end

      #: (Integer, Integer) -> void
      def self.check_stream(stream_id, type)
        return if stream_id != 0

        raise Error.new("FRAME-STREAM-ZERO", "#{TYPE_NAMES[type]} frame on stream 0 (RFC 9113 section 6)")
      end

      #: (Integer, Integer) -> void
      def self.check_connection(stream_id, type)
        return if stream_id == 0

        raise Error.new("FRAME-STREAM-NONZERO", "#{TYPE_NAMES[type]} frame on stream #{stream_id} (RFC 9113 section 6)")
      end

      # fixed is the size of the fields between Pad Length and the content.
      # A Pad Length of the frame length or more is the padding error of
      # RFC 9113 6.1. A smaller Pad Length that leaves the frame without
      # room for the fixed fields is a frame too small for its fields.
      #: (String, Integer, Integer, Integer, Integer) -> void
      def self.check_padding(buffer, position, length, flags, fixed)
        padded = (flags & FLAG_PADDED) != 0
        needed = fixed + (padded ? 1 : 0)
        pad = padded && length > 0 ? buffer.getbyte(position + HEADER_SIZE) : 0
        if padded && length > 0 && pad >= length
          raise Error.new("FRAME-PADDING", "Pad Length #{pad} is the frame length #{length} or more (RFC 9113 6.1, 6.2, 6.6)")
        end
        return if length >= needed + pad

        raise Error.new("FRAME-SHORT", "frame length #{length} is below the #{needed + pad} bytes of its fields and padding (RFC 9113 4.2)")
      end

      # The size of the fields before the content: Pad Length, then the
      # priority fields of HEADERS or the Promised Stream ID.
      #: (String, Integer) -> Integer
      def self.prefix_size(buffer, position)
        flags = flags(buffer, position)
        size = (flags & FLAG_PADDED) == 0 ? 0 : 1
        type = type(buffer, position)
        size += 5 if type == HEADERS && (flags & FLAG_PRIORITY) != 0
        size += 4 if type == PUSH_PROMISE
        size
      end
    end
  end
end
