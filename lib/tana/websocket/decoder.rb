require "tana/error"
require "tana/websocket"

module Tana
  module WebSocket
    # Reads the frames one endpoint sends: bytes go in with feed, and
    # next_event returns the code of the next message or control frame.
    # A Tana::Error identifies the rule, and close_code_for gives the status
    # code to close the connection with. The policy entries are in
    # docs/policy/websocket.md.
    class Decoder
      MAX_MESSAGE_SIZE = 1_048_576

      # Events of next_event.
      NONE = 0
      TEXT_MESSAGE = 1
      BINARY_MESSAGE = 2
      PING_FRAME = 3
      PONG_FRAME = 4
      CLOSE_FRAME = 5

      # The payload of the last event: a UTF-8 String for a text
      # message and a BINARY String otherwise. For a Close frame, the
      # reason as a UTF-8 String.
      attr_reader :payload #: String

      # The status code of the last Close frame, or NO_STATUS.
      attr_reader :close_code #: Integer

      # True when a per-message compression extension is in use: RSV1
      # is then the compressed bit of a message (RFC 7692 section 6).
      attr_accessor :compression #: bool

      # Whether the last message had the compressed bit. The payload of
      # such a message is the compressed bytes, as a BINARY String.
      attr_reader :compressed #: bool

      # masked is true for the frames of a client.
      #: (?Integer, ?bool) -> void
      def initialize(max_message_size = MAX_MESSAGE_SIZE, masked = true)
        @max_message_size = max_message_size
        @masked = masked
        @buffer = String.new(encoding: Encoding::BINARY)
        @position = 0
        @message = String.new(encoding: Encoding::BINARY)
        @message_opcode = 0
        @payload = EMPTY
        @close_code = NO_STATUS
        @compression = false
        @compressed = false
        @message_compressed = false
        @checked = 0
        @utf8_needed = 0
        @utf8_min = 0x80
        @utf8_max = 0xbf
      end

      # Adds bytes that arrived.
      #: (String) -> void
      def feed(bytes)
        if @position > 0 && @position == @buffer.bytesize
          @buffer.clear
          @position = 0
        end
        @buffer.append_as_bytes(bytes)
        nil
      end

      # The bytes held for a message or a frame that is not complete.
      #: () -> Integer
      def pending_bytes
        @buffer.bytesize - @position + @message.bytesize
      end

      # The code of the next complete message or control frame, or NONE
      # when more bytes are needed.
      #: () -> Integer
      def next_event
        while true
          available = @buffer.bytesize - @position
          return NONE if available < 2

          first = @buffer.getbyte(@position)
          second = @buffer.getbyte(@position + 1)
          opcode = first & 0x0f
          check_head(first, second, opcode)
          length = second & 0x7f
          head = 2
          if length == 126
            return NONE if available < 4

            length = (@buffer.getbyte(@position + 2) << 8) | @buffer.getbyte(@position + 3)
            raise Error.new("WEBSOCKET-LENGTH", "websocket: a payload length below 126 in 2 bytes") if length < 126

            head = 4
          elsif length == 127
            return NONE if available < 10

            length = long_length
            head = 10
          end
          if opcode < CLOSE && length > @max_message_size - @message.bytesize
            raise Error.new("WEBSOCKET-MESSAGE-LENGTH", "websocket: message longer than #{@max_message_size} bytes")
          end

          head += 4 if @masked
          start = @position + head
          if available - head < length
            if available > head && plain_text?(first, opcode)
              check_text(start, available - head, @masked)
            end
            return NONE
          end

          WebSocket.mask(@buffer, start, length, @buffer, start - 4) if @masked
          @position = start + length
          event = opcode >= CLOSE ? control(opcode, start, length) : data(first, opcode, start, length)
          compact
          return event if event != NONE
        end
      end

      # The status code for a Close frame after a Tana::Error with the
      # rule.
      #: (String) -> Integer
      def self.close_code_for(rule)
        return INVALID_DATA if rule == "WEBSOCKET-UTF8"
        return INVALID_DATA if rule == "WEBSOCKET-DEFLATE"
        return MESSAGE_TOO_BIG if rule == "WEBSOCKET-MESSAGE-LENGTH"
        return POLICY_VIOLATION if rule == "TIMEOUT-MESSAGE"
        return TRY_AGAIN_LATER if rule == "LIMIT-MESSAGE-BUFFER"

        PROTOCOL_ERROR
      end

      private

      #: (Integer, Integer) -> bool
      def plain_text?(first, opcode)
        return first & 0x40 == 0 && @message_opcode == 0 if opcode == TEXT

        opcode == CONTINUATION && @message_opcode == TEXT && !@message_compressed
      end

      # The mask restarts at each frame. A character can span several frames.
      #: (Integer, Integer, bool) -> void
      def check_text(start, length, masked)
        # Large frames often span several socket reads.
        remaining = length - @checked
        if @utf8_needed == 0 && remaining >= 128 && (!masked || RUBY_ENGINE == "ruby")
          # A copy. A slice shares the buffer, and the next feed then copies
          # the whole buffer.
          part = @buffer.unpack1("@#{start + @checked}a#{remaining}")
          if masked
            key = @buffer.byteslice(start - 4, 4) * 2
            WebSocket.mask(part, 0, remaining, key, @checked & 3)
          end
          if part.ascii_only?
            @checked = length
            return
          end
        end

        while @checked < length
          byte = @buffer.getbyte(start + @checked)
          byte ^= @buffer.getbyte(start - 4 + (@checked & 3)) if masked
          @checked += 1
          if @utf8_needed > 0
            invalid_text if byte < @utf8_min || byte > @utf8_max
            @utf8_needed -= 1
            @utf8_min = 0x80
            @utf8_max = 0xbf
          elsif byte < 0x80
            next
          elsif byte < 0xc2 || byte > 0xf4
            invalid_text
          elsif byte < 0xe0
            @utf8_needed = 1
          elsif byte < 0xf0
            @utf8_needed = 2
            @utf8_min = 0xa0 if byte == 0xe0
            @utf8_max = 0x9f if byte == 0xed
          else
            @utf8_needed = 3
            @utf8_min = 0x90 if byte == 0xf0
            @utf8_max = 0x8f if byte == 0xf4
          end
        end
      end

      def invalid_text
        raise Error.new("WEBSOCKET-UTF8", "websocket: text message that is not UTF-8")
      end

      #: (Integer, Integer, Integer) -> void
      def check_head(first, second, opcode)
        if first & 0x30 != 0 || (first & 0x40 != 0 && !(@compression && (opcode == TEXT || opcode == BINARY)))
          raise Error.new("WEBSOCKET-RSV", "websocket: a reserved bit is set")
        end
        if (opcode > BINARY && opcode < CLOSE) || opcode > PONG
          raise Error.new("WEBSOCKET-OPCODE", "websocket: reserved opcode #{opcode}")
        end
        if (second & 0x80 != 0) != @masked
          raise Error.new("WEBSOCKET-MASK", @masked ? "websocket: frame with no mask" : "websocket: frame with a mask")
        end
        return if opcode < CLOSE

        raise Error.new("WEBSOCKET-CONTROL-FRAGMENTED", "websocket: control frame with no FIN bit") if first & 0x80 == 0
        return if second & 0x7f <= MAX_CONTROL_LENGTH

        raise Error.new("WEBSOCKET-CONTROL-LENGTH", "websocket: control frame payload longer than #{MAX_CONTROL_LENGTH} bytes")
      end

      # The 8-byte payload length at @position + 2.
      #: () -> Integer
      def long_length
        if @buffer.getbyte(@position + 2) & 0x80 != 0
          raise Error.new("WEBSOCKET-LENGTH", "websocket: the first bit of an 8-byte payload length is set")
        end

        length = (uint32(@position + 2) << 32) | uint32(@position + 6)
        raise Error.new("WEBSOCKET-LENGTH", "websocket: a payload length below 65536 in 8 bytes") if length < 65_536

        length
      end

      #: (Integer) -> Integer
      def uint32(at)
        (@buffer.getbyte(at) << 24) | (@buffer.getbyte(at + 1) << 16) | (@buffer.getbyte(at + 2) << 8) | @buffer.getbyte(at + 3)
      end

      # A data frame: collects the message and returns its event at
      # the final frame.
      #: (Integer, Integer, Integer, Integer) -> Integer
      def data(first, opcode, start, length)
        if opcode == CONTINUATION
          raise Error.new("WEBSOCKET-CONTINUATION", "websocket: continuation frame with no message to continue") if @message_opcode == 0
        elsif @message_opcode != 0
          raise Error.new("WEBSOCKET-CONTINUATION", "websocket: new message inside a fragmented message")
        else
          @message_opcode = opcode
          @message_compressed = first & 0x40 != 0
        end
        text = @message_opcode == TEXT
        incremental = opcode == CONTINUATION || first & 0x80 == 0 || @checked > 0
        if text && !@message_compressed && incremental
          check_text(start, length, false)
          @checked = 0
          invalid_text if first & 0x80 != 0 && @utf8_needed > 0
        end
        @message.bytesplice(@message.bytesize, 0, @buffer, start, length)
        return NONE if first & 0x80 == 0

        payload = @message
        @message = String.new(encoding: Encoding::BINARY)
        @message_opcode = 0
        @compressed = @message_compressed
        @message_compressed = false
        if text && !@compressed
          payload.force_encoding(Encoding::UTF_8)
          invalid_text unless incremental || payload.valid_encoding?
        end
        @payload = payload
        text ? TEXT_MESSAGE : BINARY_MESSAGE
      end

      #: (Integer, Integer, Integer) -> Integer
      def control(opcode, start, length)
        if opcode != CLOSE
          @payload = @buffer.byteslice(start, length)
          return opcode == PING ? PING_FRAME : PONG_FRAME
        end
        if length == 0
          @close_code = NO_STATUS
          @payload = EMPTY
          return CLOSE_FRAME
        end
        raise Error.new("WEBSOCKET-CLOSE", "websocket: Close frame with a body of 1 byte") if length == 1

        code = (@buffer.getbyte(start) << 8) | @buffer.getbyte(start + 1)
        raise Error.new("WEBSOCKET-CLOSE", "websocket: Close frame with the status code #{code}") unless WebSocket.close_code?(code)

        reason = @buffer.byteslice(start + 2, length - 2).force_encoding(Encoding::UTF_8)
        raise Error.new("WEBSOCKET-UTF8", "websocket: Close reason that is not UTF-8") unless reason.valid_encoding?

        @close_code = code
        @payload = reason
        CLOSE_FRAME
      end

      # Drops the consumed bytes once they are most of the buffer.
      #: () -> void
      def compact
        return if @position < 4096 || @position * 2 < @buffer.bytesize

        @buffer.bytesplice(0, @position, EMPTY)
        @position = 0
      end
    end
  end
end
