require "tana/http1/request"

module Tana
  module HTTP1
    class UpgradeRequest
      MAX_LENGTH = HTTP1::Request::MAX_LENGTH
      MAX_FIELDS = HTTP1::Request::MAX_FIELDS

      attr_reader :block #: HTTP2::HPACK::Block
      attr_reader :key #: String

      #: () -> void
      def initialize
        @parser = Request.new(true)
        @block = @parser.block
        @key = ""
      end

      #: (String, ?Integer) -> Integer
      def self.size(buffer, scanned = 0)
        Request.size(buffer, MAX_LENGTH, scanned)
      end

      #: (String, Integer, String) -> void
      def parse(buffer, length, scheme)
        @parser.parse(buffer, length, scheme)
        raise Error.new("HTTP1-UPGRADE", "http1: expected a WebSocket upgrade") unless @parser.websocket?

        @block = @parser.block
        @key = @parser.websocket_key
      end
    end
  end
end
