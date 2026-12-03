require "tana/server/body_spool"
require "tana/server/write_budget"
require "tana/transport"

module Tana
  class Server
    module HTTP1
      class BaseTransport < Tana::Transport
        include BodyReader
        include WriteBudget

        CONTENT_LENGTH_ID = HTTP2::FieldName::CONTENT_LENGTH
        DATE_ID = HTTP2::FieldName.id("date")
        HEAD_METHOD = "HEAD".freeze
        EMPTY = "".freeze
        SPACE = " ".freeze
        COLON_SPACE = ": ".freeze
        CRLF = "\r\n".freeze
        HTTP11_PREFIX = "HTTP/1.1 ".freeze
        HTTP11_200_DATE = "HTTP/1.1 200 OK\r\ndate: ".freeze
        DATE_PREFIX = "date: ".freeze
        CL_PREFIX = "content-length: ".freeze
        CL_ZERO = "content-length: 0\r\n".freeze
        CONN_CLOSE = "connection: close\r\n".freeze
        CONN_KEEP_ALIVE = "connection: keep-alive\r\n".freeze
        TE_CHUNKED = "transfer-encoding: chunked\r\n".freeze
        CHUNK_END = "0\r\n\r\n".freeze
        ZERO_CRLF = "0\r\n".freeze
        NO_LIMIT = 86_400.0
        INLINE_BODY_LIMIT = 16_384
        # A closing connection cannot reuse the enlarged output buffer.
        CLOSING_BODY_LIMIT = 2_048
        EMPTY_FIELDS = Fields.new(HTTP2::HPACK::Block.new)

        # @rbs return: void
        def initialize(connection, io, server, buffer, read_scratch)
          @connection = connection
          @io = io
          @server = server
          @buffer = buffer
          @read_scratch = read_scratch
          @prebuffered = String.new(encoding: Encoding::BINARY)
          @body_budget = @server.body_budget
          @spool_budget = @server.spool_budget
          @prebuffered_reserved = 0
          @spool = nil
          @out = String.new(encoding: Encoding::BINARY, capacity: 512)
          @fields = EMPTY_FIELDS
          @version = Tana::HTTP1::Request::HTTP_1_1
          @head = false
          @websocket = false
          @websocket_key = EMPTY
          @content_length = 0
          @chunked_in = false
          @chunked_decoder = nil
          @keep_alive = false
          @stream_id = 1
          @body_remaining = 0
          @body_total = 0
          @body_complete = true
          @request_trailers = nil
          @started_at = 0.0
          @body_config = @server.config
          @rate_elapsed = 0.0
          @rate_bytes = 0
          @write_wait = 0.0
          @reset_code = -1
          @closed = false
          @upgraded = false
          @chunked_out = false
          @chunked_ended = false
          @wants_write = false
          @write_needs_read = false
          @eof = false
        end

        #: () -> bool
        def draining?
          @server.stopping?
        end

        # Resets per-request state for the next request on this connection.
        #: (Fields, Tana::HTTP1::Request, Integer) -> void
        def prepare(fields, parser, stream_id)
          release_body
          @body_key = nil
          @fields = fields
          @version = parser.version
          @head = fields.value_equal?(HTTP2::FieldName::METHOD, HEAD_METHOD)
          @websocket = parser.websocket?
          @websocket_key = parser.websocket_key
          @content_length = parser.content_length
          @chunked_in = parser.chunked?
          @chunked_decoder = @chunked_in ? Tana::HTTP1::Chunked.new(@server.config.max_body_size) : nil
          @keep_alive = parser.keep_alive?
          @stream_id = stream_id
          @body_remaining = @content_length > 0 ? @content_length : 0
          @body_total = 0
          @body_complete = !@chunked_in && @body_remaining == 0 && !@websocket
          @request_trailers = nil
          @started_at = Process.clock_gettime(Process::CLOCK_MONOTONIC)
          @write_wait = 0.0
          @reset_code = -1
          @upgraded = false
          @chunked_out = false
          @chunked_ended = false
          @wants_write = false
          @write_needs_read = false
          @eof = false
          nil
        end

        def hijackable?
          @io.is_a?(IO) && !@chunked_in && @spool.nil? && !@upgraded && !@closed
        end

        # The connection loop owns the original descriptor through teardown.
        # Give Rack a separate descriptor with the unread bytes in wire order.
        def hijack(unread)
          io = @io.dup
          io.ungetbyte(@buffer) unless @buffer.empty?
          io.ungetbyte(@prebuffered) unless @prebuffered.empty?
          io.ungetbyte(unread) unless unread.empty?
          @keep_alive = false
          @body_complete = true
          release_body
          @buffer.clear
          @io.close
          io
        rescue StandardError
          io&.close
          raise
        end

        #: () -> void
        def release_body
          release_prebuffered
          close_spool
          nil
        end

        #: () -> void
        def release_prebuffered
          if @prebuffered_reserved > 0
            @body_budget.release(@body_key, @prebuffered_reserved)
            @prebuffered_reserved = 0
          end
          @prebuffered.clear unless @prebuffered.empty?
          nil
        end

        #: () -> void
        def close_spool
          spool = @spool
          return if spool.nil?

          @spool = nil
          spool.close
          nil
        end

        #: () -> bool
        def websocket?
          @websocket
        end

        #: () -> bool
        def keep_alive?
          @keep_alive && @body_complete && !@upgraded && !cancelled?
        end

        #: () -> void
        def disable_keep_alive
          @keep_alive = false
        end

        # True when the request has body bytes that were not read.
        #: () -> bool
        def unread_body?
          !@body_complete && !@websocket && !@upgraded
        end

        #: () -> Integer
        def body_length
          return @content_length unless @chunked_in

          @body_complete ? @body_total : -1
        end

        #: () -> Fields?
        def trailers
          @request_trailers
        end

        #: () -> String?
        def read
          return read_tunnel if @upgraded
          spool = @spool
          unless spool.nil?
            chunk = spool.read
            close_spool if chunk.nil?
            return chunk
          end
          unless @prebuffered.empty?
            out = @prebuffered.dup
            release_prebuffered
            return out
          end
          return nil if @body_complete

          chunk = @chunked_in ? read_chunked_step : read_fixed_step
          Pool.progress
          chunk
        end

        #: (String, Integer) -> Integer
        def send_some(bytes, offset)
          raise Error.new("STREAM-CANCELLED", "the connection is closed") if cancelled?

          piece = offset == 0 ? bytes : bytes.byteslice(offset, bytes.bytesize - offset)
          written = @io.write_nonblock(piece, exception: false)
          if written == :wait_writable || written == :wait_readable
            @write_needs_read = written == :wait_readable
            @wants_write = written == :wait_writable
            return 0
          end
          @write_needs_read = false
          @wants_write = false

          count = 0
          count += written
          count
        rescue IOError, SystemCallError
          raise Error.new("STREAM-CANCELLED", "the connection is closed")
        end

        #: (Fields) -> void
        def send_websocket(fields)
          raise Error.new("HTTP1-UPGRADE", "http1: expected a WebSocket upgrade") unless @websocket

          @upgraded = true
          @keep_alive = false
          prepare_upgrade
          lines = "upgrade: websocket\r\nconnection: Upgrade\r\nsec-websocket-accept: #{HTTP1.accept_value(@websocket_key)}\r\n"
          format_head_into(@out, 101, fields, lines, EMPTY, true)
          write_all(@out)
        end

        #: (Integer, Fields, bool) -> void
        def send_head(status, fields, end_stream)
          if status >= 100 && status < 200
            return unless @version == Tana::HTTP1::Request::HTTP_1_1

            format_head_into(@out, status, fields, EMPTY, EMPTY, false)
            write_all(@out)
            return
          end

          no_body = @head || status == 204 || status == 205 || status == 304
          has_cl = has_field_id?(fields, CONTENT_LENGTH_ID)
          extra = EMPTY
          if no_body || has_cl
            @chunked_out = false
          elsif end_stream
            @chunked_out = false
            extra = CL_ZERO
          elsif @version == Tana::HTTP1::Request::HTTP_1_1
            @chunked_out = true
            extra = TE_CHUNKED
          else
            @chunked_out = false
            @keep_alive = false
          end

          @keep_alive = false if @server.stopping? || @connection.closing? || !@body_complete
          format_head_into(@out, status, fields, connection_header, extra, true)
          write_all(@out)
        end

        #: (String, bool) -> void
        def send_data(bytes, end_stream)
          if @upgraded
            write_all(bytes) unless bytes.empty?
            finish_write if end_stream
            return
          end
          if @chunked_out
            if bytes.empty?
              if end_stream && !@chunked_ended
                @chunked_ended = true
                write_all(CHUNK_END)
              end
            else
              @out.clear
              @out << bytes.bytesize.to_s(16) << CRLF
              @out.append_as_bytes(bytes)
              @out << CRLF
              if end_stream && !@chunked_ended
                @chunked_ended = true
                @out << CHUNK_END
              end
              write_all(@out)
            end
          else
            write_all(bytes) unless bytes.empty?
          end
        end

        #: (Integer, Fields, String) -> void
        def send_response(status, fields, body)
          @keep_alive = false if @server.stopping? || @connection.closing? || !@body_complete
          no_body = @head || status == 204 || status == 205 || status == 304
          need_cl = !no_body && !has_field_id?(fields, CONTENT_LENGTH_ID)
          extra = status == 426 && @websocket ? "upgrade: websocket\r\n" : EMPTY
          format_head_into(@out, status, fields, connection_header, extra, true, need_cl ? body.bytesize : -1)
          if no_body || body.empty?
            write_all(@out)
          elsif body.bytesize <= (@keep_alive ? INLINE_BODY_LIMIT : CLOSING_BODY_LIMIT)
            @out.append_as_bytes(body)
            write_last(@out)
          else
            write_all(@out)
            write_last(body)
          end
        end

        # True while the end of a response waits for the client with no
        # app thread.
        #: () -> bool
        def deferred?
          false
        end

        #: (Fields) -> void
        def send_trailers(fields)
          if @upgraded
            finish_write
            return
          end
          return unless @chunked_out && !@chunked_ended

          @chunked_ended = true
          @out.clear
          @out << ZERO_CRLF
          append_fields(@out, fields)
          @out << CRLF
          write_all(@out)
        end

        private

        #: (Fields, Integer) -> bool
        def has_field_id?(fields, target_id)
          Transport.has_field_id?(fields, target_id)
        end

        #: (String, Integer, Fields, String, String, bool, ?Integer) -> void
        def format_head_into(out, status, fields, extra1, extra2, include_date, content_length = -1)
          Transport.format_head_into(out, status, fields, @server.date, extra1, extra2, include_date, content_length)
        end

        #: (String, Fields) -> void
        def append_fields(out, fields)
          Transport.append_fields(out, fields)
        end

        #: () -> String?
        def read_tunnel
          while @buffer.empty?
            return nil if @eof

            wait(NO_LIMIT)
          end
          chunk = @buffer.dup
          @buffer.clear
          chunk
        end

        #: () -> bool
        def fill_tunnel
          result = @io.read_nonblock(Serving::READ_SIZE, @read_scratch, exception: false)
          if result.nil?
            @eof = true
            return true
          end
          return false if result == :wait_readable

          @buffer.append_as_bytes(@read_scratch)
          true
        rescue IOError, SystemCallError
          @eof = true
          true
        end

        #: () -> String
        def connection_header
          if !@keep_alive
            CONN_CLOSE
          elsif @version == Tana::HTTP1::Request::HTTP_1_0
            CONN_KEEP_ALIVE
          else
            EMPTY
          end
        end

        # The end of a complete response.
        #: (String) -> void
        def write_last(bytes)
          write_all(bytes)
        end

        #: (String) -> void
        def write_all(bytes)
          timeout = @server.config.write_timeout
          return if write_to_socket(bytes, timeout)

          @server.counters.count("timeout.write", @connection.id)
          @keep_alive = false
          close
          raise Error.new("TIMEOUT-WRITE", "write timed out after #{timeout} seconds")
        rescue IOError, SystemCallError
          @keep_alive = false
          raise Error.new("STREAM-CANCELLED", "the connection is closed")
        end

        def check_write_cancelled
          raise Error.new("STREAM-CANCELLED", "the connection is closed") if cancelled?
        end
      end
    end
  end
end
