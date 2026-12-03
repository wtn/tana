module Tana
  module HTTP2
    # HEADERS, CONTINUATION, HPACK field block decoding, stream opening,
    # request refusal, and trailers of Tana::HTTP2::Connection.
    class Connection
      private

        #: (Integer, Integer) -> void
        def headers(position, stream_id)
          if stream_id.even?
            connection_error(Frame::PROTOCOL_ERROR, "STREAM-ID", "HEADERS on stream #{stream_id}, which a client cannot start (RFC 9113 5.1.1)")
          end
          offset = Frame.content_offset(@input, position)
          length = Frame.content_length(@input, position)
          flags = Frame.flags(@input, position)
          end_stream = (flags & Frame::FLAG_END_STREAM) != 0
          check_block_size(length)
          if (flags & Frame::FLAG_END_HEADERS) != 0
            field_block(stream_id, end_stream, @input, offset, length)
            return
          end

          @block_stream = stream_id
          @block_end_stream = end_stream
          @block_frames = 0
          @block_deadline = @now + @header_timeout
          @block.clear
          @block.bytesplice(0, 0, @input, offset, length)
        end

        #: (Integer, Integer) -> void
        def continuation(position, stream_id)
          if @block_stream == 0
            connection_error(Frame::PROTOCOL_ERROR, "CONNECTION-CONTINUATION", "CONTINUATION without a field block in progress (RFC 9113 6.10)")
          end
          length = Frame.length(@input, position)
          end_headers = (Frame.flags(@input, position) & Frame::FLAG_END_HEADERS) != 0
          @block_frames += 1
          if @block_frames > @max_continuation_frames
            connection_error(Frame::ENHANCE_YOUR_CALM, "LIMIT-CONTINUATION-FRAMES", "more than #{@max_continuation_frames} CONTINUATION frames in a field block")
          end
          check_block_size(@block.bytesize + length)
          @block.bytesplice(@block.bytesize, 0, @input, position + Frame::HEADER_SIZE, length)
          return unless end_headers

          @block_stream = 0
          field_block(stream_id, @block_end_stream, @block, 0, @block.bytesize)
        end

        #: (Integer) -> void
        def check_block_size(size)
          return if size <= @max_header_list_size

          connection_error(Frame::ENHANCE_YOUR_CALM, "LIMIT-FIELD-BLOCK", "field block of more than #{@max_header_list_size} bytes")
        end

        # A whole field block at input[offset, length]. The field block is
        # decoded before the stream checks, so the HPACK table matches the
        # table of the peer when the stream is refused.
        #: (Integer, bool, String, Integer, Integer) -> void
        def field_block(stream_id, end_stream, input, offset, length)
          block = HPACK::Block.new
          too_large = false
          begin
            @decoder.decode(input, offset, length, block)
          rescue Error => e
            raise e unless e.rule == "HPACK-LIST-SIZE"

            too_large = true
          end

          stream = @streams[stream_id]
          if stream
            trailers(stream, block, end_stream, too_large)
          elsif stream_id > @last_stream_id
            open_stream(stream_id, block, end_stream, too_large)
          else
            reason = @closed_reasons.fetch(stream_id, -1)
            if reason == CLOSED_SENT_RESET || stream_id > @goaway_last_id
              return if end_stream && in_flight?(stream_id, 0, true)

              if @refusal_limit.hit(@now)
                connection_error(Frame::ENHANCE_YOUR_CALM, "LIMIT-REFUSALS", "too many frames on reset streams")
              end
              return
            end

            if reason == CLOSED_RECEIVED_RESET
              stream_error(stream_id, Frame::STREAM_CLOSED, "STREAM-CLOSED", "HEADERS on reset stream #{stream_id} (RFC 9113 5.1)")
            end
            if reason == CLOSED_NORMAL
              connection_error(Frame::STREAM_CLOSED, "STREAM-CLOSED", "HEADERS on closed stream #{stream_id} (RFC 9113 5.1)")
            end
            connection_error(Frame::PROTOCOL_ERROR, "STREAM-ID", "stream #{stream_id} is below the last stream #{@last_stream_id} (RFC 9113 5.1.1)")
          end
        end

        #: (Integer, HPACK::Block, bool, bool) -> void
        def open_stream(stream_id, block, end_stream, too_large)
          @last_stream_id = stream_id
          @opening = stream_id
          if stream_id > @goaway_last_id
            remember_closed(stream_id, CLOSED_SENT_RESET, end_stream ? -1 : initial_recv_window)
            record_refusal(@now)
            return
          end

          if too_large
            refuse(stream_id, 431, "HPACK-LIST-SIZE", end_stream, false)
            return
          end

          fields = Fields.new(block)
          content_length = -1
          begin
            content_length = RequestFields.check(fields, @health_path)
          rescue Error => e
            status = e.rule == "REQUEST-CONNECT-PLAIN" ? 501 : 400
            refuse(stream_id, status, e.rule, end_stream, RequestFields.malformed?(e.rule))
            return
          end
          if end_stream && content_length > 0
            refuse(stream_id, 400, "REQUEST-CONTENT-LENGTH-MISMATCH", end_stream, true)
            return
          end
          if @streams.size >= @max_concurrent_streams
            fail_stream(stream_id, Frame::REFUSED_STREAM, "LIMIT-CONCURRENT-STREAMS", end_stream ? -1 : initial_recv_window)
            return
          end

          expect = fields.get(FieldName::EXPECT)
          if expect && Fields.lowercase(expect) != "100-continue"
            refuse(stream_id, 417, "REQUEST-EXPECT", end_stream, false)
            return
          end

          tunnel = fields.include?(FieldName::NAMES[FieldName::PROTOCOL])
          health = end_stream && !@health_path.empty? && fields.value_equal?(FieldName::PATH, @health_path) &&
            (fields.value_equal?(FieldName::METHOD, "GET") || fields.value_equal?(FieldName::METHOD, "HEAD"))
          if @pending_headers && !health && !@pending_headers.reserve(stream_id, fields, end_stream)
            fail_stream(stream_id, Frame::REFUSED_STREAM, "LIMIT-PENDING-HEADERS", end_stream ? -1 : initial_recv_window)
            if @pending_headers.refused_limit?(@now, block.size)
              fail_connection(Frame::ENHANCE_YOUR_CALM, "LIMIT-REFUSED-HEADERS", "too many rejected header bytes")
            end
            return
          end
          stream = Stream.new(stream_id, fields, content_length, tunnel, @peer_initial_window, initial_recv_window)
          @streams[stream_id] = stream
          event(EVENT_HEADERS, stream_id, 0, HPACK::Block::EMPTY)
          finish_remote(stream) if end_stream
        end

        # Answers a request before the request reached the app, with a
        # status and the rule id as the body, and closes the stream. A
        # malformed request is then reset with PROTOCOL_ERROR (RFC 9113
        # 8.1.1), and another unfinished request with NO_ERROR.
        #: (Integer, Integer, String, bool, bool) -> void
        def refuse(stream_id, status, rule, end_stream, malformed)
          size = rule.bytesize + 1
          body = size <= @peer_initial_window && size <= @send_window
          @block_out.clear
          @encoder.start(@block_out)
          status_text = (status >= 0 && status < 600) ? STATUS_STRINGS[status] : status.to_s
          @encoder.field(@block_out, FieldName::NAMES[FieldName::STATUS], status_text)
          @encoder.field(@block_out, DATE, @date) unless @date.empty?
          if body
            @encoder.field(@block_out, FieldName::NAMES[FieldName::CONTENT_TYPE], TEXT_PLAIN)
            @encoder.field(@block_out, FieldName::NAMES[FieldName::CONTENT_LENGTH], size.to_s)
          end
          Frame.write_headers(@output, stream_id, @block_out, !body, @peer_max_frame_size)
          if body
            Frame.write_header(@output, size, Frame::DATA, Frame::FLAG_END_STREAM, stream_id)
            @output.append_as_bytes(rule)
            @output << 0x0a
            @send_window -= size
          end
          if malformed
            Frame.write_rst_stream(@output, stream_id, Frame::PROTOCOL_ERROR)
          elsif !end_stream
            Frame.write_rst_stream(@output, stream_id, Frame::NO_ERROR)
          end
          remember_closed(stream_id, CLOSED_SENT_RESET, end_stream ? -1 : initial_recv_window)
          event(EVENT_REFUSED, stream_id, status, rule)
          return unless @refusal_limit.hit(@now)

          connection_error(Frame::ENHANCE_YOUR_CALM, "LIMIT-REFUSALS", "too many refused requests")
        end

        #: (Stream, HPACK::Block, bool, bool) -> void
        def trailers(stream, block, end_stream, too_large)
          id = stream.id
          if stream.remote_closed
            stream_error(id, Frame::STREAM_CLOSED, "STREAM-CLOSED", "HEADERS after END_STREAM (RFC 9113 5.1)")
          end
          if stream.tunnel
            stream_error(id, Frame::PROTOCOL_ERROR, "REQUEST-TRAILERS-TUNNEL", "HEADERS on an extended CONNECT stream")
          end
          unless end_stream
            stream_error(id, Frame::PROTOCOL_ERROR, "REQUEST-TRAILERS-OPEN", "trailers without END_STREAM (RFC 9113 8.1)")
          end
          if too_large
            stream_error(id, Frame::PROTOCOL_ERROR, "HPACK-LIST-SIZE", "trailers above SETTINGS_MAX_HEADER_LIST_SIZE (RFC 9113 10.5.1)")
          end
          fields = Fields.new(block)
          begin
            RequestFields.check_trailers(fields)
          rescue Error => e
            stream_error(id, Frame::PROTOCOL_ERROR, e.rule, e.message)
          end
          if @pending_headers && !@pending_headers.trailers(id, fields)
            fail_stream(id, Frame::CANCEL, "LIMIT-PENDING-HEADERS")
            if @pending_headers.refused_limit?(@now, block.size)
              fail_connection(Frame::ENHANCE_YOUR_CALM, "LIMIT-REFUSED-HEADERS", "too many rejected header bytes")
            end
            return
          end
          stream.trailers = fields
          finish_remote(stream)
        end
    end
  end
end
