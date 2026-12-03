module Tana
  module HTTP2
    # Frame parsing, flow control, stream closure, and error handling
    # of Tana::HTTP2::Connection.
    class Connection
      private

        # True after the client connection preface (RFC 9113 3.4).
        #: () -> bool
        def preface
          return true if @preface_done

          expected = Frame::PREFACE
          length = @input.bytesize < expected.bytesize ? @input.bytesize : expected.bytesize
          i = 0
          while i < length
            if @input.getbyte(i) != expected.getbyte(i)
              fail_connection(Frame::PROTOCOL_ERROR, "CONNECTION-PREFACE", "invalid connection preface (RFC 9113 3.4)")
              return false
            end
            i += 1
          end
          return false if length < expected.bytesize

          @position = expected.bytesize
          @preface_done = true
          true
        end

        #: () -> void
        def compact
          if @closed || @position == @input.bytesize
            @input.clear
            @position = 0
          elsif @position >= INPUT_COMPACT_AT
            @input.bytesplice(0, @position, HPACK::Block::EMPTY)
            @position = 0
          end
        end

        #: (Integer, Integer, Integer, String) -> void
        def event(code, stream_id, error_code, rule)
          @event_codes << code
          @event_streams << stream_id
          @event_sources << (code == EVENT_DATA || code == EVENT_END_STREAM ? @streams[stream_id] : nil)
          @event_errors << error_code
          @event_rules << rule
        end

        # Raises a connection error of the code.
        #: (Integer, String, String) -> void
        def connection_error(code, rule, message)
          @error_code = code
          @error_stream = 0
          raise Error.new(rule, message)
        end

        # Raises a stream error of the code.
        #: (Integer, Integer, String, String) -> void
        def stream_error(stream_id, code, rule, message)
          @error_code = code
          @error_stream = stream_id
          raise Error.new(rule, message)
        end

        # Turns an error from the frame at @position into a stream error or
        # a connection error. An error raised by Tana::HTTP2::Frame or by the HPACK
        # decoder has no code in @error_code.
        #: (Error) -> void
        def failed(error)
          rule = error.rule
          if @error_code < 0
            stream_id = @input.bytesize - @position >= Frame::HEADER_SIZE ? Frame.stream_id(@input, @position) : 0
            if rule == "HPACK-LIST-OVERFLOW"
              @error_code = Frame::ENHANCE_YOUR_CALM
              @error_stream = 0
            elsif rule.start_with?("HPACK-")
              @error_code = Frame::COMPRESSION_ERROR
              @error_stream = 0
            else
              @error_code = Frame.error_code(rule)
              @error_stream = Frame.stream_error?(rule, stream_id) ? stream_id : 0
              # RST_STREAM is invalid on idle streams.
              if stream_id > @last_stream_id && (rule == "FRAME-WINDOW-UPDATE-ZERO" || rule == "FRAME-PRIORITY-SIZE")
                @error_stream = 0
              end
            end
          end
          if @error_stream == 0
            fail_connection(@error_code, rule, error.message)
          else
            fail_stream(@error_stream, @error_code, rule)
          end
        end

        #: (Integer, String, String) -> void
        def fail_connection(code, rule, message)
          return if @closed

          @closed = true
          Frame.write_goaway(@output, @goaway_final ? @goaway_last_id : @last_stream_id, code, message)
          event(EVENT_CLOSE, 0, code, rule)
        end

        # Sends RST_STREAM for a stream error and closes the stream.
        #: (Integer, Integer, String, ?Integer) -> void
        def fail_stream(stream_id, code, rule, recv_window = -1)
          Frame.write_rst_stream(@output, stream_id, code)
          stream = @streams[stream_id]
          if stream
            forget(stream, CLOSED_SENT_RESET)
            event(EVENT_RESET, stream_id, code, rule)
          else
            remember_closed(stream_id, CLOSED_SENT_RESET, recv_window) if stream_id <= @last_stream_id
            event(EVENT_REFUSED, stream_id, 0, rule) if stream_id == @opening
          end
          return if rule == "LIMIT-PENDING-HEADERS" && @pending_headers&.shared?

          return unless @refusal_limit.hit(@now)

          fail_connection(Frame::ENHANCE_YOUR_CALM, "LIMIT-REFUSALS", "too many stream errors")
        end

        #: () -> Integer
        def initial_recv_window
          window = @initial_window_size
          window = Frame::DEFAULT_WINDOW_SIZE if !@settings_acked && window < Frame::DEFAULT_WINDOW_SIZE
          window
        end

        # nginx acknowledges SETTINGS after its first response, so the
        # deadline starts again while a request is open and after the last.
        #: (Float) -> bool
        def settings_due?(now)
          return true if @streams.empty? && !@settings_restart

          @settings_restart = false
          @settings_deadline = now + @settings_timeout
          false
        end

        #: (Stream, Integer) -> void
        def forget(stream, reason)
          @pending_headers&.forget(stream.id)
          @streams.delete(stream.id)
          @settings_restart = true if !@settings_acked && @streams.empty?
          window = -1
          if reason == CLOSED_SENT_RESET && !stream.remote_closed
            window = stream.recv_window < 0 ? 0 : stream.recv_window
          end
          remember_closed(stream.id, reason, window)
          release_connection(stream.unconsumed)
          stream.unconsumed = 0
        end

        # window is the receive window left to a stream that was reset
        # before the end of its request, and -1 for other streams.
        #: (Integer, Integer, ?Integer) -> void
        def remember_closed(id, reason, window = -1)
          @closed_order << id unless @closed_reasons.key?(id)
          @closed_reasons[id] = reason
          if window >= 0
            @closed_windows[id] = window
          else
            @closed_windows.delete(id)
          end
          return if @closed_order.length <= CLOSED_MEMORY

          evicted = @closed_order.shift
          @closed_reasons.delete(evicted)
          @closed_windows.delete(evicted)
        end

        #: (Stream) -> void
        def finish_local(stream)
          stream.local_closed = true
          forget(stream, CLOSED_NORMAL) if stream.remote_closed
        end

        #: (Stream) -> void
        def finish_remote(stream)
          if stream.content_length >= 0 && stream.received != stream.content_length
            stream_error(stream.id, Frame::PROTOCOL_ERROR, "REQUEST-CONTENT-LENGTH-MISMATCH", "DATA length differs from content-length (RFC 9113 8.1.1)")
          end
          stream.remote_closed = true
          event(EVENT_END_STREAM, stream.id, 0, HPACK::Block::EMPTY)
          forget(stream, CLOSED_NORMAL) if stream.local_closed
        end

        # Returns count bytes of connection window to the peer, in batches
        # of half the window.
        #: (Integer) -> void
        def release_connection(count)
          @recv_unacked += count
          return if @recv_unacked * 2 < @connection_window_size || @closed

          Frame.write_window_update(@output, 0, @recv_unacked)
          @recv_window += @recv_unacked
          @recv_unacked = 0
        end

        #: (Stream, Integer) -> void
        def release_stream(stream, count)
          stream.unacked += count
          return if stream.remote_closed || stream.unacked == 0 || stream.unacked * 2 < @initial_window_size

          Frame.write_window_update(@output, stream.id, stream.unacked)
          stream.recv_window += stream.unacked
          stream.unacked = 0
        end

        # One whole frame at position.
        #: (Integer) -> void
        def frame(position)
          type = Frame.type(@input, position)
          stream_id = Frame.stream_id(@input, position)
          if @block_stream != 0 && (type != Frame::CONTINUATION || stream_id != @block_stream)
            connection_error(Frame::PROTOCOL_ERROR, "CONNECTION-FIELD-BLOCK", "frame of type #{type} inside a field block (RFC 9113 4.3)")
          end
          if !@settings_received && (type != Frame::SETTINGS || (Frame.flags(@input, position) & Frame::FLAG_ACK) != 0)
            connection_error(Frame::PROTOCOL_ERROR, "CONNECTION-PREFACE", "the first frame is not a SETTINGS frame (RFC 9113 3.4)")
          end
          Frame.check(@input, position)
          case type
          when Frame::DATA then data(position, stream_id)
          when Frame::HEADERS then headers(position, stream_id)
          when Frame::RST_STREAM then rst_stream(position, stream_id)
          when Frame::SETTINGS then settings(position)
          when Frame::PUSH_PROMISE
            connection_error(Frame::PROTOCOL_ERROR, "CONNECTION-PUSH-PROMISE", "PUSH_PROMISE from a client (RFC 9113 8.4)")
          when Frame::PING then ping(position)
          when Frame::GOAWAY then peer_goaway(position)
          when Frame::WINDOW_UPDATE then window_update(position, stream_id)
          when Frame::CONTINUATION then continuation(position, stream_id)
          end
        end

        #: (Integer, Integer) -> void
        def data(position, stream_id)
          length = Frame.length(@input, position)
          if length > @recv_window
            connection_error(Frame::FLOW_CONTROL_ERROR, "FLOW-CONNECTION-WINDOW", "DATA passes the connection window (RFC 9113 6.9.1)")
          end
          @recv_window -= length
          stream = @streams[stream_id]
          if stream.nil?
            release_connection(length)
            if stream_id.even? || stream_id > @last_stream_id
              connection_error(Frame::PROTOCOL_ERROR, "STREAM-IDLE", "DATA on idle stream #{stream_id} (RFC 9113 5.1)")
            end
            if @closed_reasons.fetch(stream_id, -1) == CLOSED_SENT_RESET
              record_refusal(@now) unless in_flight?(stream_id, length, (Frame.flags(@input, position) & Frame::FLAG_END_STREAM) != 0)
              return
            end
            if stream_id > @goaway_last_id
              record_refusal(@now)
              return
            end

            stream_error(stream_id, Frame::STREAM_CLOSED, "STREAM-CLOSED", "DATA on closed stream #{stream_id} (RFC 9113 5.1)")
          end

          content = Frame.content_length(@input, position)
          end_stream = (Frame.flags(@input, position) & Frame::FLAG_END_STREAM) != 0
          stream.unconsumed += length
          if stream.remote_closed
            stream_error(stream_id, Frame::STREAM_CLOSED, "STREAM-CLOSED", "DATA after END_STREAM (RFC 9113 5.1)")
          end
          if length > 0 && length > stream.recv_window
            stream_error(stream_id, Frame::FLOW_CONTROL_ERROR, "FLOW-STREAM-WINDOW", "DATA passes the stream window (RFC 9113 6.9.1)")
          end
          stream.recv_window -= length
          stream.received += content
          if stream.content_length >= 0 && stream.received > stream.content_length
            stream_error(stream_id, Frame::PROTOCOL_ERROR, "REQUEST-CONTENT-LENGTH-MISMATCH", "DATA length differs from content-length (RFC 9113 8.1.1)")
          end
          if content == 0 && !end_stream && @empty_frame_limit.hit(@now)
            connection_error(Frame::ENHANCE_YOUR_CALM, "LIMIT-EMPTY-FRAMES", "too many empty frames")
          end

          # The padding and the Pad Length byte are consumed on arrival.
          padding = length - content
          if padding > 0
            stream.unconsumed -= padding
            release_stream(stream, padding)
            release_connection(padding)
          end
          if content > 0
            body = stream.body
            if body.frozen?
              body = String.new(encoding: Encoding::BINARY)
              stream.body = body
            end
            body.bytesplice(body.bytesize, 0, @input, Frame.content_offset(@input, position), content)
            unless stream.data_pending
              stream.data_pending = true
              event(EVENT_DATA, stream_id, 0, HPACK::Block::EMPTY)
            end
          end
          finish_remote(stream) if end_stream
        end

        # Whether a frame on a reset stream fits what the peer could send
        # before it read the RST_STREAM. The end of the request is the last.
        #: (Integer, Integer, bool) -> bool
        def in_flight?(stream_id, length, end_stream)
          remaining = @closed_windows.fetch(stream_id, -1)
          if remaining < 0 || length > remaining || (length == 0 && !end_stream)
            @closed_windows.delete(stream_id) if remaining >= 0
            return false
          end

          if end_stream
            @closed_windows.delete(stream_id)
          else
            step = length < SMALL_WINDOW_UPDATE ? SMALL_WINDOW_UPDATE : length
            @closed_windows[stream_id] = remaining > step ? remaining - step : 0
          end
          true
        end

        #: (Integer, Integer) -> void
        def rst_stream(position, stream_id)
          code = Frame.uint32(@input, position + Frame::HEADER_SIZE)
          stream = @streams[stream_id]
          if stream
            # Go sends a PING with a RST_STREAM.
            @ping_credit += 1 if @ping_credit < MAX_CREDIT
            forget(stream, CLOSED_RECEIVED_RESET)
            event(EVENT_RESET, stream_id, code, HPACK::Block::EMPTY)
          elsif stream_id.even? || stream_id > @last_stream_id
            connection_error(Frame::PROTOCOL_ERROR, "STREAM-IDLE", "RST_STREAM on idle stream #{stream_id} (RFC 9113 6.4)")
          end
          return unless @reset_limit.hit(@now)

          connection_error(Frame::ENHANCE_YOUR_CALM, "LIMIT-RESETS", "too many RST_STREAM frames")
        end

        #: (Integer) -> void
        def settings(position)
          if (Frame.flags(@input, position) & Frame::FLAG_ACK) != 0
            if !@settings_acked && @initial_window_size < Frame::DEFAULT_WINDOW_SIZE
              delta = @initial_window_size - Frame::DEFAULT_WINDOW_SIZE
              @streams.each_value { |stream| stream.recv_window += delta }
            end
            @settings_acked = true
            return
          end

          @settings_received = true
          if @settings_limit.hit(@now)
            connection_error(Frame::ENHANCE_YOUR_CALM, "LIMIT-SETTINGS", "too many SETTINGS frames")
          end
          count = Frame.setting_count(@input, position)
          if count > MAX_SETTINGS_PER_FRAME
            connection_error(Frame::ENHANCE_YOUR_CALM, "LIMIT-SETTINGS", "more than #{MAX_SETTINGS_PER_FRAME} settings in one SETTINGS frame")
          end
          i = 0
          while i < count
            id = Frame.setting_id(@input, position, i)
            value = Frame.setting_value(@input, position, i)
            Frame.check_setting(id, value)
            apply_setting(id, value)
            i += 1
          end
          Frame.write_settings_ack(@output)
        end

        #: (Integer, Integer) -> void
        def apply_setting(id, value)
          case id
          when Frame::SETTINGS_HEADER_TABLE_SIZE
            @encoder.max_table_size = value
          when Frame::SETTINGS_MAX_FRAME_SIZE
            @peer_max_frame_size = value
          when Frame::SETTINGS_INITIAL_WINDOW_SIZE
            delta = value - @peer_initial_window
            @peer_initial_window = value
            return if delta == 0

            @streams.each_value do |stream|
              stream.send_window += delta
              if stream.send_window > Frame::MAX_WINDOW_SIZE
                connection_error(Frame::FLOW_CONTROL_ERROR, "FLOW-WINDOW-OVERFLOW", "stream window above 2**31-1 (RFC 9113 6.9.2)")
              end
            end
            window_event(0) if delta > 0
          end
        end

        #: (Integer) -> void
        def window_event(stream_id)
          if stream_id == 0
            return if @window_event_all

            @window_event_all = true
            event(EVENT_WINDOW, 0, 0, HPACK::Block::EMPTY)
            return
          end
          return if @window_event_all || @window_event_streams[stream_id]

          @window_event_streams[stream_id] = true
          event(EVENT_WINDOW, stream_id, 0, HPACK::Block::EMPTY)
        end

        #: (Integer) -> void
        def ping(position)
          return if (Frame.flags(@input, position) & Frame::FLAG_ACK) != 0

          if @ping_credit > 0
            @ping_credit -= 1
          elsif @ping_limit.hit(@now)
            connection_error(Frame::ENHANCE_YOUR_CALM, "LIMIT-PINGS", "too many PING frames")
          end
          Frame.write_ping(@output, true, @input, position + Frame::HEADER_SIZE)
        end

        #: (Integer) -> void
        def peer_goaway(position)
          @peer_goaway = true
          event(EVENT_GOAWAY, 0, Frame.uint32(@input, position + Frame::HEADER_SIZE + 4), HPACK::Block::EMPTY)
        end

        # HAProxy returns the bytes of each DATA frame with a WINDOW_UPDATE
        # for the stream and one for the connection. A peer that holds back
        # a response with small updates gets no such allowance.
        #: (Integer) -> bool
        def returns_data?(stream_id)
          blocked = @send_blocked
          unless stream_id == 0
            stream = @streams[stream_id]
            blocked = !stream.nil? && stream.send_blocked
          end
          return false if blocked || @update_credit <= 0

          @update_credit -= 1
          true
        end

        #: (Integer, Integer) -> void
        def window_update(position, stream_id)
          increment = Frame.uint31(@input, position + Frame::HEADER_SIZE)
          if increment < SMALL_WINDOW_UPDATE && !returns_data?(stream_id) && @window_update_limit.hit(@now)
            connection_error(Frame::ENHANCE_YOUR_CALM, "LIMIT-WINDOW-UPDATES", "too many small WINDOW_UPDATE frames")
          end
          if stream_id == 0
            @send_blocked = false
            @send_window += increment
            if @send_window > Frame::MAX_WINDOW_SIZE
              connection_error(Frame::FLOW_CONTROL_ERROR, "FLOW-WINDOW-OVERFLOW", "connection window above 2**31-1 (RFC 9113 6.9.1)")
            end
            window_event(0)
            return
          end

          stream = @streams[stream_id]
          if stream.nil?
            return if stream_id.odd? && stream_id <= @last_stream_id

            connection_error(Frame::PROTOCOL_ERROR, "STREAM-IDLE", "WINDOW_UPDATE on idle stream #{stream_id} (RFC 9113 5.1)")
          end
          stream.send_blocked = false
          stream.send_window += increment
          if stream.send_window > Frame::MAX_WINDOW_SIZE
            stream_error(stream_id, Frame::FLOW_CONTROL_ERROR, "FLOW-WINDOW-OVERFLOW", "stream window above 2**31-1 (RFC 9113 6.9.1)")
          end
          window_event(stream_id)
        end
    end
  end
end
