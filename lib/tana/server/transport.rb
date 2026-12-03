require "tana/server/body_queue"

require "tana/error"
require "tana/fields"
require "tana/transport"

module Tana
  class Server
    # The transport of one request: what Tana::Response and Tana::Body
    # call, over one stream of a Session. An app thread calls the public
    # methods. The Session calls the other methods with its mutex held.
    class Transport < Tana::Transport
      include BodyQueue

      attr_reader :stream_id #: Integer
      attr_reader :fields #: Fields
      attr_accessor :received #: Integer
      # Body bytes already reported to the engine as consumed.
      attr_accessor :preconsumed #: Integer
      attr_accessor :ended #: bool
      attr_accessor :request_trailers #: Fields?
      attr_accessor :dispatched #: bool
      # Waits for an app thread of its connection.
      attr_accessor :held #: bool
      attr_accessor :reset_code #: Integer
      attr_reader :content_length #: Integer
      attr_accessor :tunnel #: bool
      attr_accessor :woken #: bool
      attr_accessor :wants_output #: bool
      # Output bytes this stream has buffered in the engine since the last
      # take_output.
      attr_accessor :output_bytes #: Integer
      attr_accessor :response_status #: Integer
      attr_accessor :response_bytes #: Integer
      attr_accessor :write_wait #: Float
      attr_accessor :health #: bool
      attr_accessor :metrics #: bool
      attr_reader :started_at #: Float
      attr_accessor :queued_at #: Float
      attr_accessor :queue_seconds #: Float
      attr_accessor :rate_mark #: Float
      attr_accessor :rate_bytes #: Integer

      # The rest of a complete response that needs no app thread.
      attr_accessor :deferred_body #: String?
      attr_accessor :deferred_offset #: Integer
      # The status of an unsent head, or 0.
      attr_accessor :deferred_status #: Integer
      attr_accessor :deferred_fields #: Fields
      # When the output of a deferred response stopped, or -1.0.
      attr_accessor :stalled_at #: Float
      attr_accessor :app_done #: bool
      # The response budget was full, or the request is a tunnel.
      attr_accessor :undeferrable #: bool
      attr_accessor :request #: Request?
      attr_accessor :client_key #: String?
      # Time an app thread waited for output room, and the response bytes
      # at the first wait.
      attr_accessor :blocked_seconds #: Float
      attr_accessor :blocked_from #: Integer

      #: (Session, Integer, Fields, Integer, Float) -> void
      def initialize(session, stream_id, fields, content_length, now)
        @session = session
        @stream_id = stream_id
        @fields = fields
        @content_length = content_length
        @condition = nil
        @chunks = nil
        @spool = nil
        @body_discarded = false
        @buffered_bytes = 0
        @received = 0
        @preconsumed = 0
        @ended = false
        @request_trailers = nil
        @dispatched = false
        @held = false
        @reset_code = -1
        @health = false
        @metrics = false
        @tunnel = false
        @woken = false
        @wants_output = false
        @output_bytes = 0
        @response_status = 0
        @response_bytes = 0
        @write_wait = 0.0
        @started_at = now
        @queued_at = now
        @queue_seconds = 0.0
        @rate_mark = now
        @rate_bytes = 0
        @deferred_body = nil
        @deferred_offset = 0
        @deferred_status = 0
        @deferred_fields = fields
        @stalled_at = -1.0
        @app_done = false
        @undeferrable = false
        @request = nil
        @client_key = nil
        @blocked_seconds = 0.0
        @blocked_from = -1
      end

      # Frees the request fields after the app returned.
      #: (Fields) -> void
      def drop_fields(empty)
        @fields = empty
        @request_trailers = nil
      end

      # Called by Session with its mutex held.
      # @rbs return: void
      def wait_on(mutex, timeout = nil)
        (@condition ||= ConditionVariable.new).wait(mutex, timeout)
        nil
      end

      #: () -> void
      def broadcast
        @condition&.broadcast
      end

      #: () -> bool
      def awaiting_body?
        !@ended && !@tunnel && @reset_code < 0
      end

      # Called by Tana::Server::Pool on an app thread.
      #: () -> void
      def run
        @session.run(self)
      end

      # Called by Tana::Server::Pool when no app thread took the request.
      #: () -> void
      def refuse
        @session.refuse(self)
      end

      # The body length the app sees: content-length, or the bytes
      # received when the body ended before the app started, or -1.
      #: () -> Integer
      def body_length
        return @content_length if @content_length >= 0

        @ended ? @received : -1
      end

      #: () -> bool
      def cancelled?
        @session.cancelled?(self)
      end

      #: () -> bool
      def draining?
        @session.draining?
      end

      # The next body chunk, or nil after the last. Waits for a chunk.
      #: () -> String?
      def read
        @session.read(self)
      end

      # Waits up to seconds: 1 for a body chunk or the end of the
      # request, 2 for a wake, 0 after the time.
      #: (Float) -> Integer
      def wait(seconds)
        @session.wait(self, seconds)
      end

      # Makes the current or the next wait return 2.
      #: () -> void
      def wake
        @session.wake(self)
      end

      # Sends the bytes from offset that the send windows take now, and
      # returns the count. Does not wait.
      #: (String, Integer) -> Integer
      def send_some(bytes, offset)
        @session.send_some(self, bytes, offset)
      end

      #: () -> Fields?
      def trailers
        @request_trailers
      end

      #: (Integer, Fields, bool) -> void
      def send_head(status, fields, end_stream)
        @session.send_head(self, status, fields, end_stream)
      end

      # Waits while the send windows are empty.
      #: (String, bool) -> void
      def send_data(bytes, end_stream)
        @session.send_data(self, bytes, end_stream)
      end

      # A final response head and the whole body, written together.
      #: (Integer, Fields, String) -> void
      def send_response(status, fields, body)
        @session.send_response(self, status, fields, body)
      end

      #: (Fields) -> void
      def send_trailers(fields)
        @session.send_trailers(self, fields)
      end

      # Ends the stream with RST_STREAM.
      #: (Integer) -> void
      def reset(code)
        @session.reset(self, code)
      end
    end
  end
end
