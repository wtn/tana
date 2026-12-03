require "tana/error"
require "tana/transport"
require "tana/websocket"
require "tana/websocket/decoder"
require "tana/websocket/extension"

module Tana
  module WebSocket
    # A WebSocket over the transport of an accepted extended CONNECT
    # request (RFC 8441): messages in with read, messages out with
    # write. One thread reads; write, ping and close may come from
    # another thread. The policy entries are in
    # docs/policy/websocket.md.
    class Connection
      IDLE_TIMEOUT = 30.0
      PONG_TIMEOUT = 10.0
      CLOSE_TIMEOUT = 5.0
      TIMEOUT = "TIMEOUT-TUNNEL".freeze
      MESSAGE_TIMEOUT = "TIMEOUT-MESSAGE".freeze
      MESSAGE_BUFFER = "LIMIT-MESSAGE-BUFFER".freeze
      SLOW = "WEBSOCKET-SLOW-CONSUMER".freeze
      SLOW_REASON = "SLOW-CONSUMER".freeze
      MAX_PENDING_BYTES = 1_048_576
      # Results of the wait of the transport.
      TIMED_OUT = 0
      READABLE = 1
      WOKEN = 2
      # The wait with no idle timeout.
      NO_LIMIT = 86_400.0
      # RST_STREAM CANCEL (RFC 9113 section 7).
      CANCEL = 8

      # The status code of the Close frame that ended the connection:
      # the code of the peer, or the code sent for an error, NO_STATUS
      # for a Close frame with no code, and ABNORMAL while open and
      # after a stream that ended with no Close frame.
      attr_reader :close_code #: Integer

      # The reason of the Close frame of the peer, or "".
      attr_reader :close_reason #: String

      # The rule id of the error that ended the connection, or nil.
      attr_reader :error #: String?

      # Seconds with no bytes from the peer before read sends a Ping.
      # 0 for no Ping.
      attr_accessor :idle_timeout #: Float

      # Seconds to wait for bytes after that Ping before the connection
      # is closed with TIMEOUT-TUNNEL.
      attr_accessor :pong_timeout #: Float

      # Seconds close waits for the Close frame of the peer. 0 for no
      # limit.
      attr_accessor :close_timeout #: Float

      # The most bytes enqueue holds for a peer that does not read. A
      # connection above it is closed as a slow consumer.
      attr_accessor :max_pending_bytes #: Integer

      # The limits on an incomplete message, or nil. The server sets them.
      attr_accessor :input_limit

      # Framed bytes still in this connection's outbox.
      #: () -> Integer
      def pending_bytes
        @mutex.synchronize { @outbox.bytesize }
      end

      # transport has read, which returns the next chunk of the stream
      # or nil at its end, wait(seconds), which returns TIMED_OUT,
      # READABLE or WOKEN, wake, send_data(bytes, end_stream), which
      # waits for send window, send_some(bytes, offset), which returns
      # the count of bytes the window took and does not wait, and
      # reset(code).
      #: (Transport, ?Integer, ?Extension?) -> void
      def initialize(transport, max_message_size = Decoder::MAX_MESSAGE_SIZE, extension = nil)
        @transport = transport
        @max_message_size = max_message_size
        @extension = extension
        @decoder = Decoder.new(max_message_size, true)
        @decoder.compression = !extension.nil?
        @writer = Mutex.new
        @writing = false
        @mutex = Mutex.new
        @text = false
        @close_sent = false
        @closed = false
        @close_code = ABNORMAL
        @close_reason = EMPTY
        @error = nil
        @idle_timeout = IDLE_TIMEOUT
        @pong_timeout = PONG_TIMEOUT
        @close_timeout = CLOSE_TIMEOUT
        @ping_sent = false
        @input_limit = nil
        @closing = false
        @close_deadline = -1.0
        @max_pending_bytes = MAX_PENDING_BYTES
        @outbox = String.new(encoding: Encoding::BINARY)
        @queued = false
        @partial = false
        @slow = false
      end

      # The next message: a UTF-8 String for a text message and a
      # BINARY String for a binary message, or nil after the end of
      # the connection. Answers a Ping with a Pong and a Close with a
      # Close. Waits for the message.
      #: () -> String?
      def read
        while !closed?
          event = Decoder::NONE
          begin
            event = @decoder.next_event
          rescue Error => e
            failed(e.rule)
            return nil
          end
          if event == Decoder::NONE
            return nil unless fill
          elsif event == Decoder::TEXT_MESSAGE || event == Decoder::BINARY_MESSAGE
            @text = event == Decoder::TEXT_MESSAGE
            return @decoder.payload unless @decoder.compressed

            message = inflated
            return message unless message.nil?
          elsif event == Decoder::PING_FRAME
            send_frame(PONG, @decoder.payload)
            return nil unless drain
          elsif event == Decoder::CLOSE_FRAME
            @close_code = @decoder.close_code
            @close_reason = @decoder.payload
            begin
              send_close(@close_code, EMPTY)
            rescue Error
              nil
            end
            finish
          end
        end
        nil
      end

      # Whether the last message of read was a text message.
      #: () -> bool
      def text?
        @text
      end

      # Sends a text message. The String is UTF-8.
      #: (String) -> void
      def write(text)
        WebSocket.check_text(text)
        send_frame(TEXT, text)
      end

      #: (String) -> Connection
      def <<(text)
        write(text)
        self
      end

      # Like write, waits for the send window for previously queued bytes.
      #: () -> Connection
      def flush
        write_frames(-1, EMPTY)
        self
      end

      # Sends a binary message.
      #: (String) -> void
      def write_binary(bytes)
        send_frame(BINARY, bytes)
      end

      # Sends a text message without waiting for the peer: what the
      # send window does not take is held, up to max_pending_bytes, and
      # sent by the thread that reads the connection. False after the
      # close, and for a peer that fell more than the bound behind,
      # whose connection is then closed with SLOW-CONSUMER. Callable
      # from each thread.
      #: (String) -> bool
      def enqueue(text)
        WebSocket.check_text(text)
        enqueue_frame(TEXT, text)
      end

      #: (String) -> bool
      def enqueue_binary(bytes)
        enqueue_frame(BINARY, bytes)
      end

      # Sends a Ping with a payload of at most 125 bytes.
      #: (?String) -> void
      def ping(payload = EMPTY)
        send_frame(PING, payload)
      end

      # Sends a Close frame, reads up to the Close frame of the peer and
      # ends the stream. Messages that arrive in between are dropped.
      #: (?Integer, ?String) -> void
      def close(code = NORMAL, reason = EMPTY)
        return if closed?

        begin
          send_close(code, reason)
        rescue Error => e
          raise if e.rule == "WEBSOCKET-CLOSE" || e.rule == "WEBSOCKET-UTF8"

          finish
          return
        end
        @mutex.synchronize { @closing = true }
        while read
        end
      end

      # Sends a Close frame and returns. The thread that reads the
      # connection goes on to the Close frame of the peer, for at most
      # close_timeout seconds. For a close from a thread other than the
      # reading thread.
      #: (?Integer, ?String) -> void
      def shutdown(code = NORMAL, reason = EMPTY)
        wake = false
        frame = String.new(encoding: Encoding::BINARY)
        WebSocket.append_close(frame, code, reason)
        begin
          @mutex.synchronize do
            return if @closed

            @closing = true
            unless @close_sent
              @close_sent = true
              queue_frame(frame, false)
            end
            wake = true
          end
          @transport.wake if wake
        rescue Error
          nil
        end
        nil
      end

      #: () -> bool
      def closing?
        @mutex.synchronize { @closing || @closed }
      end

      def closed?
        @mutex.synchronize { @closed }
      end

      private

      # The last message of the decoder, decompressed, or nil after a
      # message outside the rules.
      #: () -> String?
      def inflated
        extension = @extension
        return nil if extension.nil?

        message = EMPTY
        begin
          message = extension.inflate(@decoder.payload, @max_message_size)
        rescue Error => e
          failed(e.rule)
          return nil
        end
        return message unless @text

        message.force_encoding(Encoding::UTF_8)
        return message if message.valid_encoding?

        failed("WEBSOCKET-UTF8")
        nil
      end

      # Reads the next chunk of the stream into the decoder. False at
      # the end of the stream, after a reset, and after a timeout.
      #: () -> bool
      def fill
        chunk = nil
        input = @input_limit
        unless input.nil? || input.hold(@decoder.pending_bytes)
          failed(MESSAGE_BUFFER)
          return false
        end
        begin
          return false unless wait_for_bytes

          chunk = @transport.read
        rescue Error
          finish
          return false
        end
        if chunk.nil?
          finish
          return false
        end
        @ping_sent = false
        input&.received(chunk.bytesize)
        @decoder.feed(chunk)
        true
      end

      # Waits for bytes of the peer: sends a Ping after idle_timeout
      # seconds of silence, and gives up pong_timeout seconds later.
      # Sends what enqueue holds when the transport wakes the wait.
      # False after the connection was ended for a timeout or for a slow
      # consumer.
      #: () -> bool
      def wait_for_bytes
        started = -1.0
        while true
          return false unless drain

          closing = @mutex.synchronize { @closing }
          if closing && @close_timeout > 0.0
            if @close_deadline < 0.0
              @close_deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + @close_timeout
              left = @close_timeout
            else
              left = @close_deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
            end
            if left <= 0.0
              finish
              return false
            end
            result = @transport.wait(left)
            return true if result == READABLE
            next if result == WOKEN

            finish
            return false
          end

          limit = @idle_timeout
          limit = @pong_timeout if @ping_sent
          limit = @close_timeout if closing
          timed = limit > 0.0
          input = @input_limit
          check = input.nil? ? -1.0 : input.left
          return true if !timed && !@queued && check < 0.0

          # A wake does not restart the time.
          left = timed ? limit : NO_LIMIT
          if timed && started >= 0.0
            left = limit - (Process.clock_gettime(Process::CLOCK_MONOTONIC) - started)
          elsif timed
            started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
          end
          early = check >= 0.0 && check < left
          left = check if early
          result = TIMED_OUT
          if left > 0.0
            began = Process.clock_gettime(Process::CLOCK_MONOTONIC)
            result = @transport.wait(left)
            waited = Process.clock_gettime(Process::CLOCK_MONOTONIC) - began
            unless input.nil? || input.waited(waited)
              failed(MESSAGE_TIMEOUT)
              return false
            end
          end
          return true if result == READABLE
          next if result == WOKEN || early || !timed

          started = -1.0
          if closing || @mutex.synchronize { @closing }
            finish
            return false
          end
          if @ping_sent
            @error = TIMEOUT
            @close_code = GOING_AWAY
            send_close(GOING_AWAY, TIMEOUT)
            finish
            return false
          end
          send_frame(PING, EMPTY)
          @ping_sent = true
        end
      end

      # Sends what the window takes of the bytes enqueue holds. False
      # after a slow consumer was closed.
      #: () -> bool
      def drain
        slow = false
        @mutex.synchronize do
          slow = @slow
          flush_outbox unless slow
        end
        return true unless slow

        slow_consumer
        false
      end

      # With the mutex held.
      #: () -> void
      def flush_outbox
        return if @writing

        until @outbox.empty?
          sent = @transport.send_some(@outbox, 0)
          break if sent == 0

          @outbox.bytesplice(0, sent, EMPTY)
          @partial = !@outbox.empty?
        end
        nil
      end

      # With the mutex held: gives the frame to the transport as far as
      # the window takes it, behind what is already held.
      #: (String, ?bool) -> void
      def queue_frame(frame, check_limit = true)
        @queued = true
        if !@writing && @outbox.empty?
          sent = @transport.send_some(frame, 0)
          return if sent == frame.bytesize

          @partial = sent > 0
          @outbox.bytesplice(0, 0, frame, sent, frame.bytesize - sent)
        else
          @outbox.append_as_bytes(frame)
          # The window may have reopened before the reader handled its wake.
          flush_outbox if check_limit && !@slow && @outbox.bytesize > @max_pending_bytes
        end
        @slow = true if check_limit && @outbox.bytesize > @max_pending_bytes
        nil
      end

      #: (Integer, String) -> String
      def frame_for(opcode, payload)
        frame = String.new(encoding: Encoding::BINARY, capacity: payload.bytesize + 10)
        extension = @extension
        if !extension.nil? && opcode < CLOSE && extension.deflate?(payload.bytesize)
          WebSocket.append_compressed(frame, opcode, extension.deflate(payload))
        else
          WebSocket.append(frame, opcode, payload, true)
        end
        frame
      end

      #: (Integer, String) -> bool
      def enqueue_frame(opcode, payload)
        wake = false
        accepted = false
        deferred_flush = false
        begin
          @mutex.synchronize do
            unless @close_sent || @slow || @closed
              # Built with the mutex held: the deflate context has to see
              # the messages in the order of the wire.
              if @transport.deferred_send?
                queue_frame(frame_for(opcode, payload), false)
                deferred_flush = @outbox.bytesize > @max_pending_bytes
                wake = !@outbox.empty?
                accepted = true
              else
                queue_frame(frame_for(opcode, payload))
                wake = !@outbox.empty?
                accepted = !@slow
              end
            end
          end
          if deferred_flush
            @transport.flush_deferred do
              @mutex.synchronize do
                unless @closed || @close_sent || @slow
                  flush_outbox
                  @slow = true if @outbox.bytesize > @max_pending_bytes
                end
              end
            end
            @mutex.synchronize do
              wake = !@outbox.empty? || @slow
              accepted = !@slow && !@closed && !@close_sent
            end
          end
          @transport.wake if wake
        rescue Error
          return false
        end
        accepted
      end

      # A peer that fell more than max_pending_bytes behind: drops what
      # is held, sends a Close frame with 1008 when no frame is partly
      # sent and the window takes the Close frame, and resets the stream
      # otherwise.
      #: () -> void
      def slow_consumer
        @error = SLOW
        @close_code = POLICY_VIOLATION
        begin
          sent_close = @mutex.synchronize do
            @closed = true
            @extension&.close
            partial = @partial || @writing
            @outbox.clear
            @partial = false
            @close_sent = true
            frame = String.new(encoding: Encoding::BINARY)
            WebSocket.append_close(frame, POLICY_VIOLATION, SLOW_REASON)
            sent = partial ? 0 : @transport.send_some(frame, 0)
            sent == frame.bytesize
          end
          sent_close ? @transport.send_data(EMPTY, true) : @transport.reset(CANCEL)
        rescue Error
          nil
        end
        nil
      end

      #: (Integer, String) -> void
      def send_frame(opcode, payload)
        if opcode >= CLOSE && payload.bytesize > MAX_CONTROL_LENGTH
          raise Error.new("WEBSOCKET-CONTROL-LENGTH", "websocket: control frame payload longer than #{MAX_CONTROL_LENGTH} bytes")
        end

        return write_frames(opcode, payload) if opcode < CLOSE
        if @transport.deferred_send?
          @transport.flush_deferred { send_frame(opcode, payload) }
          return
        end

        wake = @mutex.synchronize do
          return if @close_sent && opcode == PONG
          raise Error.new("WEBSOCKET-CLOSED", "websocket: write after the Close frame") if @close_sent

          queue_frame(frame_for(opcode, payload))
          !@outbox.empty?
        end
        @transport.wake if wake
        nil
      end

      # Serialize blocking writers separately. Enqueue can append to a fresh
      # outbox while the previous frames wait for credit.
      #: (Integer, String) -> void
      def write_frames(opcode, payload)
        @writer.synchronize do
          held = nil
          frame = nil
          @mutex.synchronize do
            if opcode < 0
              return if @closed || @slow || @outbox.empty?
            else
              raise Error.new("WEBSOCKET-CLOSED", "websocket: write after the Close frame") if @close_sent

              frame = frame_for(opcode, payload)
            end
            unless @outbox.empty?
              held = @outbox
              @outbox = String.new(encoding: Encoding::BINARY)
              @partial = false
            end
            @writing = true
          end
          begin
            @transport.send_data(held, false) if held
            @transport.send_data(frame, false) if frame
          ensure
            wake = @mutex.synchronize do
              @writing = false
              !@outbox.empty?
            end
            @transport.wake if wake
          end
        end
        nil
      end

      # Sends the Close frame once.
      #: (Integer, String) -> void
      def send_close(code, reason)
        frame = String.new(encoding: Encoding::BINARY)
        WebSocket.append_close(frame, code, reason)
        @mutex.synchronize do
          unless @close_sent
            @close_sent = true
            queue_frame(frame, false)
          end
        end
        nil
      end

      # A frame outside the policy: closes with the code of the rule.
      #: (String) -> void
      def failed(rule)
        @error = rule
        @close_code = Decoder.close_code_for(rule)
        begin
          send_close(@close_code, rule)
        rescue Error
          nil
        end
        finish
      end

      # Ends the stream. Held bytes that the window does not take now
      # are dropped, and the stream is then reset.
      #: () -> void
      def finish
        begin
          sent = @mutex.synchronize do
            return if @closed

            @closed = true
            @close_sent = true
            @extension&.close
            flush_outbox
            complete = !@writing && @outbox.empty?
            @outbox.clear
            complete
          end
          sent ? @transport.send_data(EMPTY, true) : @transport.reset(CANCEL)
        rescue Error
          nil
        end
        nil
      end
    end
  end
end
