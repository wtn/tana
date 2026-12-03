require "tana/error"
require "tana/http2/field_name"
require "tana/fields"
require "tana/http2/frame"
require "tana/http2/hpack/block"
require "tana/http2/hpack/decoder"
require "tana/http2/hpack/encoder"
require "tana/http2/rate_limit"
require "tana/http2/request_fields"
require "tana/http2/stream"

module Tana
  module HTTP2
    # The server side of one HTTP/2 connection, with no IO, threads or
    # clock. receive takes the bytes of the peer, next_event returns what
    # happened, the send methods take the response, and take_output
    # returns the bytes for the peer. A call that counts against a time
    # window or arms a deadline takes now, in seconds.
    #
    # The object is not thread-safe.
    class Connection
      EVENT_NONE = 0
      # A request head is complete. event_stream_id is the stream.
      EVENT_HEADERS = 1
      # Body bytes arrived on the stream.
      EVENT_DATA = 2
      # The request is complete.
      EVENT_END_STREAM = 3
      # The stream ended early, by RST_STREAM from the peer or by a stream
      # error. event_error_code is the error code, and event_rule is the
      # rule of a stream error.
      EVENT_RESET = 4
      # A send window opened. event_stream_id is the stream, or 0 for the
      # connection window and for a change of the initial window size.
      EVENT_WINDOW = 5
      # A request was refused before EVENT_HEADERS. event_rule is the
      # rule, and event_error_code is the status sent, or 0 for a
      # RST_STREAM with no response.
      EVENT_REFUSED = 6
      # The peer sent GOAWAY with event_error_code.
      EVENT_GOAWAY = 7
      # A connection error. A GOAWAY with event_error_code is in the
      # output, and the connection takes no more input.
      EVENT_CLOSE = 8

      CLOSED_NORMAL = 0
      CLOSED_SENT_RESET = 1
      CLOSED_RECEIVED_RESET = 2
      CLOSED_MEMORY = 256

      INPUT_COMPACT_AT = 65_536
      MAX_SETTINGS_PER_FRAME = 64
      SMALL_WINDOW_UPDATE = 1024
      TEXT_PLAIN = "text/plain".freeze
      DATE = "date".freeze
      LIMIT_PERIOD = 10.0
      # A trusted proxy sends the resets, refused requests, PINGs and window
      # updates of many users on one connection.
      PROXY_FACTOR = 20
      # Bounds the unused allowances for small WINDOW_UPDATE and PING frames.
      MAX_CREDIT = 10_000

      # The value of the date field for a response the engine writes
      # itself, or "" for none. The engine has no clock; the server sets
      # the value.
      attr_accessor :date #: String
      # The path the server answers itself, or "". A request for it
      # passes with no :authority and no host.
      attr_accessor :health_path #: String
      # Optional server budget for the fields of open requests.
      attr_writer :pending_headers
      # DATA and END_STREAM can outlive the stream table entry.
      attr_reader :event_source #: Stream?
      attr_reader :event_stream_id #: Integer
      attr_reader :event_error_code #: Integer
      attr_reader :event_rule #: String
      # The highest stream id of a request the peer started.
      attr_reader :last_stream_id #: Integer

      # The limits count events in a period of 10 seconds.
      #: (?max_concurrent_streams: Integer, ?initial_window_size: Integer, ?connection_window_size: Integer, ?max_frame_size: Integer, ?max_header_list_size: Integer, ?max_continuation_frames: Integer, ?reset_limit: Integer, ?refusal_limit: Integer, ?settings_limit: Integer, ?ping_limit: Integer, ?empty_frame_limit: Integer, ?window_update_limit: Integer, ?settings_timeout: Float, ?header_timeout: Float, ?trusted_proxy: bool) -> void
      def initialize(max_concurrent_streams: 100, initial_window_size: 262_144, connection_window_size: 1_048_576,
                     max_frame_size: 16_384, max_header_list_size: 65_536, max_continuation_frames: 16,
                     reset_limit: 500, refusal_limit: 100, settings_limit: 100, ping_limit: 100,
                     empty_frame_limit: 100, window_update_limit: 500, settings_timeout: 10.0, header_timeout: 10.0,
                     trusted_proxy: false)
        if trusted_proxy
          reset_limit *= PROXY_FACTOR
          refusal_limit *= PROXY_FACTOR
          ping_limit *= PROXY_FACTOR
          window_update_limit *= PROXY_FACTOR
        end
        @max_concurrent_streams = max_concurrent_streams
        @initial_window_size = initial_window_size
        @connection_window_size = connection_window_size < Frame::DEFAULT_WINDOW_SIZE ? Frame::DEFAULT_WINDOW_SIZE : connection_window_size
        @max_frame_size = max_frame_size
        @max_header_list_size = max_header_list_size
        @max_continuation_frames = max_continuation_frames
        @reset_limit = RateLimit.new(reset_limit, LIMIT_PERIOD)
        @refusal_limit = RateLimit.new(refusal_limit, LIMIT_PERIOD)
        @rejection_limit = RateLimit.new(reset_limit, LIMIT_PERIOD)
        @settings_limit = RateLimit.new(settings_limit, LIMIT_PERIOD)
        @ping_limit = RateLimit.new(ping_limit, LIMIT_PERIOD)
        @empty_frame_limit = RateLimit.new(empty_frame_limit, LIMIT_PERIOD)
        @window_update_limit = RateLimit.new(window_update_limit, LIMIT_PERIOD)
        @settings_timeout = settings_timeout
        @header_timeout = header_timeout

        @decoder = HPACK::Decoder.new(max_table_size: 4096, max_header_list_size: max_header_list_size)
        @encoder = HPACK::Encoder.new(max_table_size: 4096)
        @input = HPACK::Block::EMPTY_BINARY.dup
        @date = HPACK::Block::EMPTY
        @health_path = HPACK::Block::EMPTY
        @position = 0
        @output = HPACK::Block::EMPTY_BINARY.dup
        @block_out = HPACK::Block::EMPTY_BINARY.dup

        @pending_headers = nil
        @streams = {}
        @closed_reasons = {}
        @closed_windows = {}
        @closed_order = []
        @last_stream_id = 0
        @started = false
        @preface_done = false
        @settings_received = false
        @settings_acked = false
        @settings_deadline = -1.0
        @settings_restart = false
        @closed = false
        @goaway_sent = false
        @goaway_final = false
        @goaway_last_id = Frame::MAX_STREAM_ID
        @peer_goaway = false

        @send_window = Frame::DEFAULT_WINDOW_SIZE
        @recv_window = Frame::DEFAULT_WINDOW_SIZE
        @recv_unacked = 0
        @send_blocked = false
        @update_credit = 0
        @ping_credit = 0
        @peer_initial_window = Frame::DEFAULT_WINDOW_SIZE
        @peer_max_frame_size = Frame::MIN_FRAME_SIZE

        @block = HPACK::Block::EMPTY_BINARY.dup
        @block_stream = 0
        @block_end_stream = false
        @block_frames = 0
        @block_deadline = -1.0

        @error_code = -1
        @error_stream = 0
        @opening = 0
        @now = 0.0

        @event_codes = []
        @event_streams = []
        @event_sources = []
        @event_source = nil
        @event_errors = []
        @event_rules = []
        @event_head = 0
        @event_stream_id = 0
        @event_error_code = 0
        @event_rule = HPACK::Block::EMPTY
        @window_event_all = false
        @window_event_streams = {}
      end

      # Writes the SETTINGS frame of the server and the connection
      # WINDOW_UPDATE, and arms the deadline for the acknowledgement.
      #: (Float) -> void
      def start(now)
        return if @started

        @started = true
        Frame.write_settings(@output, 6)
        Frame.write_setting(@output, Frame::SETTINGS_MAX_CONCURRENT_STREAMS, @max_concurrent_streams)
        Frame.write_setting(@output, Frame::SETTINGS_INITIAL_WINDOW_SIZE, @initial_window_size)
        Frame.write_setting(@output, Frame::SETTINGS_MAX_FRAME_SIZE, @max_frame_size)
        Frame.write_setting(@output, Frame::SETTINGS_MAX_HEADER_LIST_SIZE, @max_header_list_size)
        Frame.write_setting(@output, Frame::SETTINGS_ENABLE_CONNECT_PROTOCOL, 1)
        Frame.write_setting(@output, Frame::SETTINGS_NO_RFC7540_PRIORITIES, 1)
        if @connection_window_size > Frame::DEFAULT_WINDOW_SIZE
          Frame.write_window_update(@output, 0, @connection_window_size - Frame::DEFAULT_WINDOW_SIZE)
          @recv_window = @connection_window_size
        end
        @settings_deadline = now + @settings_timeout
      end

      # Takes bytes from the peer and processes each whole frame.
      #: (String, Float) -> void
      def receive(bytes, now)
        return if @closed

        @now = now
        @input.append_as_bytes(bytes)
        return unless preface

        until @closed
          @error_code = -1
          @opening = 0
          size = 0
          begin
            size = Frame.size(@input, @position, @max_frame_size)
            break if size == 0

            frame(@position)
          rescue Error => e
            failed(e)
          end
          @position += size
          # Let the server retire completed streams before admitting more.
          if @streams.size >= @max_concurrent_streams && @position + 3 < @input.bytesize &&
              @input.getbyte(@position + 3) == Frame::HEADERS && block_given?
            yield
          end
        end
        compact
      end

      # Applies the deadlines that passed at now.
      #: (Float) -> void
      def tick(now)
        return if @closed

        @now = now
        if !@settings_acked && @settings_deadline >= 0.0 && now >= @settings_deadline && settings_due?(now)
          fail_connection(Frame::SETTINGS_TIMEOUT, "TIMEOUT-SETTINGS-ACK", "no SETTINGS acknowledgement within #{@settings_timeout} seconds")
        elsif @block_stream != 0 && now >= @block_deadline
          fail_connection(Frame::ENHANCE_YOUR_CALM, "TIMEOUT-HEADERS", "field block not complete within #{@header_timeout} seconds")
        end
        nil
      end

      # The earliest deadline, or -1.0.
      #: () -> Float
      def next_deadline
        return -1.0 if @closed

        deadline = -1.0
        deadline = @settings_deadline if !@settings_acked && @settings_deadline >= 0.0
        deadline = @block_deadline if @block_stream != 0 && (deadline < 0.0 || @block_deadline < deadline)
        deadline
      end

      # The code of the next event, or EVENT_NONE. The event_ readers
      # describe the event until the next call.
      #: () -> Integer
      def next_event
        if @event_head == @event_codes.length
          if @event_head > 0
            @event_codes.clear
            @event_streams.clear
            @event_sources.clear
            @event_source = nil
            @event_errors.clear
            @event_rules.clear
            @event_head = 0
          end
          return EVENT_NONE
        end

        code = @event_codes[@event_head]
        @event_stream_id = @event_streams[@event_head]
        @event_source = @event_sources[@event_head]
        @event_error_code = @event_errors[@event_head]
        @event_rule = @event_rules[@event_head]
        @event_head += 1
        if code == EVENT_WINDOW
          if @event_stream_id == 0
            @window_event_all = false
            @window_event_streams.clear
          else
            @window_event_streams.delete(@event_stream_id)
          end
        end
        code
      end

      # The bytes for the peer since the last call.
      #: () -> String
      def take_output
        return HPACK::Block::EMPTY if @output.bytesize == 0

        output = @output
        @output = HPACK::Block::EMPTY_BINARY.dup
        output
      end

      #: () -> Integer
      def output_size
        @output.bytesize
      end

      #: () -> bool
      def closed?
        @closed
      end

      # True after the preface and the first SETTINGS frame of the peer.
      #: () -> bool
      def ready?
        @settings_received
      end

      # Writes a PING frame with the 8 bytes at opaque[0].
      #: (String) -> void
      def send_ping(opaque)
        return if @closed

        Frame.write_ping(@output, false, opaque, 0)
      end

      # The open stream with the id, or nil.
      #: (Integer) -> Stream?
      def stream(id)
        @streams[id]
      end

      #: () -> Integer
      def stream_count
        @streams.size
      end

      # The request body bytes that arrived since the last call. The
      # caller reports the bytes to consume when the app has read them.
      #: (Stream) -> String
      def take_body(stream)
        body = stream.body
        stream.body = HPACK::Block::EMPTY
        stream.data_pending = false
        body
      end

      # Reports count body bytes of the stream as read by the app, which
      # returns flow-control window to the peer in batches.
      #: (Integer, Integer) -> void
      def consume(stream_id, count)
        stream = @streams[stream_id]
        return if stream.nil? || @closed

        count = stream.unconsumed if count > stream.unconsumed
        stream.unconsumed -= count
        release_stream(stream, count)
        release_connection(count)
      end

      STATUS_STRINGS = Array.new(600) { |code| code.to_s.freeze }.freeze

      # Writes a response head: an informational head for a status below
      # 200, and a final head otherwise. False when the stream is gone or
      # its response has ended.
      #: (Integer, Integer, Fields, bool) -> bool
      def send_head(stream_id, status, fields, end_stream)
        stream = @streams[stream_id]
        return false if stream.nil? || stream.local_closed || @closed

        @block_out.clear
        @encoder.start(@block_out)
        if status == 200
          @block_out << 0x88 # Indexed :status 200, RFC 7541 Appendix A.
        else
          status_text = (status >= 0 && status < 600) ? STATUS_STRINGS[status] : status.to_s
          @encoder.field(@block_out, FieldName::NAMES[FieldName::STATUS], status_text)
        end
        block = fields.block
        i = 0
        while i < block.count
          @encoder.field_at(@block_out, block, i)
          i += 1
        end
        Frame.write_headers(@output, stream_id, @block_out, end_stream, @peer_max_frame_size)
        @pending_headers&.release(stream_id) if stream.tunnel && status == 200
        stream.head_sent = true if status >= 200
        finish_local(stream) if end_stream
        true
      end

      # Writes the trailers, which end the response.
      #: (Integer, Fields) -> bool
      def send_trailers(stream_id, fields)
        stream = @streams[stream_id]
        return false if stream.nil? || stream.local_closed || @closed

        @block_out.clear
        @encoder.start(@block_out)
        block = fields.block
        i = 0
        while i < block.count
          @encoder.field_at(@block_out, block, i)
          i += 1
        end
        Frame.write_headers(@output, stream_id, @block_out, true, @peer_max_frame_size)
        finish_local(stream)
        true
      end

      # Writes DATA frames with bytes[offset, length] as far as the send
      # windows allow. Returns the count of bytes accepted, or -1 when the
      # stream is gone or its response has ended. END_STREAM is sent when
      # end_stream is true and the count equals length.
      #: (Integer, String, Integer, Integer, bool) -> Integer
      def send_data(stream_id, bytes, offset, length, end_stream)
        stream = @streams[stream_id]
        return -1 if stream.nil? || stream.local_closed || @closed

        if RUBY_ENGINE == "ruby" && length > @peer_max_frame_size && stream.send_window > @peer_max_frame_size &&
           @send_window > @peer_max_frame_size && bytes.encoding != Encoding::BINARY
          bytes = bytes.b
        end
        sent = 0
        while sent < length
          size = length - sent
          size = stream.send_window if stream.send_window < size
          size = @send_window if @send_window < size
          size = @peer_max_frame_size if @peer_max_frame_size < size
          if size <= 0
            stream.send_blocked = true if stream.send_window <= 0
            @send_blocked = true if @send_window <= 0
            break
          end

          last = end_stream && sent + size == length
          Frame.write_data(@output, stream_id, bytes, offset + sent, size, last)
          stream.send_window -= size
          @send_window -= size
          sent += size
          # The peer may return this frame to the stream and the connection.
          @update_credit += 2 if @update_credit < MAX_CREDIT
        end
        Frame.write_data(@output, stream_id, bytes, offset, 0, true) if length == 0 && end_stream
        finish_local(stream) if end_stream && sent == length
        sent
      end

      # The bytes send_data accepts for the stream now.
      #: (Integer) -> Integer
      def send_capacity(stream_id)
        stream = @streams[stream_id]
        return 0 if stream.nil?

        capacity = stream.send_window < @send_window ? stream.send_window : @send_window
        capacity < 0 ? 0 : capacity
      end

      # Ends the stream with RST_STREAM. False when the stream is gone.
      #: (Integer, Integer) -> bool
      def reset(stream_id, code)
        stream = @streams[stream_id]
        return false if stream.nil? || @closed

        Frame.write_rst_stream(@output, stream_id, code)
        forget(stream, CLOSED_SENT_RESET)
        true
      end

      # The first GOAWAY of a graceful shutdown (RFC 9113 6.8), with the
      # last stream id 2**31-1. The connection takes new streams until
      # goaway_final.
      #: () -> void
      def goaway
        return if @closed || @goaway_sent

        @goaway_sent = true
        Frame.write_goaway(@output, Frame::MAX_STREAM_ID, Frame::NO_ERROR, HPACK::Block::EMPTY)
      end

      # The second GOAWAY, with the last stream id processed. A request on
      # a higher stream id is ignored from here on.
      #: () -> void
      def goaway_final
        return if @closed || @goaway_final

        @goaway_sent = true
        @goaway_final = true
        @goaway_last_id = @last_stream_id
        Frame.write_goaway(@output, @last_stream_id, Frame::NO_ERROR, HPACK::Block::EMPTY)
      end

      # Counts an early server-side rejection (413, 503, stream cap)
      # against the refusal rate limit. Closes the connection if exceeded.
      #: (Float) -> bool
      def record_refusal(now)
        return false if @closed || !@refusal_limit.hit(now)

        fail_connection(Frame::ENHANCE_YOUR_CALM, "LIMIT-REFUSALS", "too many refused requests")
        true
      end

      # Counts an answered request whose body is too large. The answer
      # costs the server no more than a reset request.
      #: (Float) -> bool
      def record_rejection(now)
        return false if @closed || !@rejection_limit.hit(now)

        fail_connection(Frame::ENHANCE_YOUR_CALM, "LIMIT-REFUSALS", "too many rejected requests")
        true
      end

      # Ends the connection with a GOAWAY of the code. No event follows.
      #: (Integer, String) -> void
      def close(code, debug)
        return if @closed

        @closed = true
        Frame.write_goaway(@output, @goaway_final ? @goaway_last_id : @last_stream_id, code, debug)
      end
    end
  end
end

require "tana/http2/connection/framing"
require "tana/http2/connection/headers"
