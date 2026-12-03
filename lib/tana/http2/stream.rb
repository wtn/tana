require "tana/fields"

module Tana
  module HTTP2
    # The state of one request stream inside Tana::HTTP2::Connection.
    class Stream
      attr_reader :id #: Integer
      # The request fields.
      attr_reader :fields #: Fields
      # The request body bytes that arrived and were not taken yet.
      attr_accessor :body #: String
      # The request trailers, or nil.
      attr_accessor :trailers #: Fields?
      # The value of content-length, or -1.
      attr_reader :content_length #: Integer
      # True for an extended CONNECT stream (RFC 8441).
      attr_reader :tunnel #: bool
      # The count of DATA content bytes received.
      attr_accessor :received #: Integer
      attr_accessor :send_window #: Integer
      attr_accessor :recv_window #: Integer
      # True after the send window held back response bytes.
      attr_accessor :send_blocked #: bool
      # Body bytes received that the app has not consumed.
      attr_accessor :unconsumed #: Integer
      # Body bytes consumed for which no WINDOW_UPDATE was sent.
      attr_accessor :unacked #: Integer
      # True after END_STREAM from the peer.
      attr_accessor :remote_closed #: bool
      # True after END_STREAM to the peer.
      attr_accessor :local_closed #: bool
      # True after a response head with a final status.
      attr_accessor :head_sent #: bool
      # True while an EVENT_DATA for the stream is queued and body is not taken.
      attr_accessor :data_pending #: bool

      #: (Integer, Fields, Integer, bool, Integer, Integer) -> void
      def initialize(id, fields, content_length, tunnel, send_window, recv_window)
        @id = id
        @fields = fields
        @body = HPACK::Block::EMPTY
        @trailers = nil
        @content_length = content_length
        @tunnel = tunnel
        @received = 0
        @send_window = send_window
        @recv_window = recv_window
        @send_blocked = false
        @unconsumed = 0
        @unacked = 0
        @remote_closed = false
        @local_closed = false
        @head_sent = false
        @data_pending = false
      end

      # Frees the request fields after the app returned.
      #: (Fields) -> void
      def drop_fields(empty)
        @fields = empty
        @trailers = nil
      end
    end
  end
end
