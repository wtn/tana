require "tana/error"

module Tana
  # The frame format of RFC 6455: the opcodes, the status codes, and
  # the writer of frames. Tana::WebSocket::Decoder reads frames. The
  # policy entries are in docs/policy/websocket.md.
  module WebSocket
    CONTINUATION = 0x0
    TEXT = 0x1
    BINARY = 0x2
    CLOSE = 0x8
    PING = 0x9
    PONG = 0xa

    # Status codes of RFC 6455 7.4.1.
    NORMAL = 1000
    GOING_AWAY = 1001
    PROTOCOL_ERROR = 1002
    UNSUPPORTED_DATA = 1003
    NO_STATUS = 1005
    ABNORMAL = 1006
    INVALID_DATA = 1007
    POLICY_VIOLATION = 1008
    MESSAGE_TOO_BIG = 1009
    INTERNAL_ERROR = 1011
    TRY_AGAIN_LATER = 1013

    MAX_CONTROL_LENGTH = 125

    # The value of sec-websocket-version (RFC 6455 4.1).
    VERSION = "13".freeze

    # Appends a frame with no mask, as a server sends it, to a BINARY
    # String. Returns the String.
    #: (String, Integer, String, bool) -> String
    def self.append(out, opcode, payload, fin)
      append_head(out, opcode, payload.bytesize, fin, 0)
      out.append_as_bytes(payload)
    end

    # Appends a data frame with the compressed bit (RFC 7692 section 6)
    # and no mask. payload is the compressed message.
    #: (String, Integer, String) -> String
    def self.append_compressed(out, opcode, payload)
      append_head(out, opcode | 0x40, payload.bytesize, true, 0)
      out.append_as_bytes(payload)
    end

    # Appends a frame with the 4-byte masking key, as a client sends it.
    #: (String, Integer, String, bool, String) -> String
    def self.append_masked(out, opcode, payload, fin, key)
      length = payload.bytesize
      append_head(out, opcode, length, fin, 0x80)
      out.append_as_bytes(key)
      start = out.bytesize
      out.append_as_bytes(payload)
      mask(out, start, length, key, 0)
      out
    end

    # Appends a Close frame with a status code and a reason of at most
    # 123 bytes. NO_STATUS gives a Close frame with no body.
    #: (String, Integer, String) -> String
    def self.append_close(out, code, reason)
      return append(out, CLOSE, EMPTY, true) if code == NO_STATUS

      raise Error.new("WEBSOCKET-CLOSE", "websocket: invalid close code #{code}") unless close_code?(code)

      check_text(reason)
      reason = reason.b
      length = reason.bytesize
      if length > MAX_CONTROL_LENGTH - 2
        length = MAX_CONTROL_LENGTH - 2
        length -= 1 while (reason.getbyte(length) & 0xc0) == 0x80
      end
      append_head(out, CLOSE, length + 2, true, 0)
      out << (code >> 8) << (code & 0xff)
      out.bytesplice(out.bytesize, 0, reason, 0, length)
      out
    end

    #: (String) -> void
    def self.check_text(text)
      utf8 = text.encoding == Encoding::UTF_8 ? text : text.dup.force_encoding(Encoding::UTF_8)
      raise Error.new("WEBSOCKET-UTF8", "websocket: invalid UTF-8") unless utf8.valid_encoding?
    end

    # XORs length bytes of a BINARY String at offset with the masking
    # key at key_offset of key (RFC 6455 5.3).
    #: (String, Integer, Integer, String, Integer) -> void
    def self.mask(bytes, offset, length, key, key_offset)
      if length >= 64 && (!bytes.equal?(key) || key_offset + 4 <= offset || key_offset >= offset + length)
        if RUBY_ENGINE == "ruby"
          IO::Buffer.for(bytes) do |buffer|
            payload = buffer.slice(offset, length)
            if bytes.equal?(key)
              payload.xor!(buffer.slice(key_offset, 4))
            else
              IO::Buffer.for(key) { |mask| payload.xor!(mask.slice(key_offset, 4)) }
            end
          end
          return nil
        end
      end

      first = key.getbyte(key_offset)
      second = key.getbyte(key_offset + 1)
      third = key.getbyte(key_offset + 2)
      fourth = key.getbyte(key_offset + 3)
      position = offset
      stop = offset + length
      last = stop - 3
      while position < last
        bytes.setbyte(position, bytes.getbyte(position) ^ first)
        bytes.setbyte(position + 1, bytes.getbyte(position + 1) ^ second)
        bytes.setbyte(position + 2, bytes.getbyte(position + 2) ^ third)
        bytes.setbyte(position + 3, bytes.getbyte(position + 3) ^ fourth)
        position += 4
      end
      if position < stop
        bytes.setbyte(position, bytes.getbyte(position) ^ first)
        bytes.setbyte(position + 1, bytes.getbyte(position + 1) ^ second) if position + 1 < stop
        bytes.setbyte(position + 2, bytes.getbyte(position + 2) ^ third) if position + 2 < stop
      end
      nil
    end

    # Whether an endpoint may send the status code in a Close frame
    # (RFC 6455 7.4.1 and 7.4.2).
    #: (Integer) -> bool
    def self.close_code?(code)
      (code >= 1000 && code <= 1003) || (code >= 1007 && code <= 1014) || (code >= 3000 && code <= 4999)
    end

    EMPTY = "".b.freeze

    #: (String, Integer, Integer, bool, Integer) -> void
    def self.append_head(out, opcode, length, fin, mask_bit)
      out << (fin ? 0x80 | opcode : opcode)
      if length < 126
        out << (mask_bit | length)
      elsif length < 65_536
        out << (mask_bit | 126) << (length >> 8) << (length & 0xff)
      else
        out << (mask_bit | 127)
        shift = 56
        while shift >= 0
          out << ((length >> shift) & 0xff)
          shift -= 8
        end
      end
      nil
    end
  end
end
