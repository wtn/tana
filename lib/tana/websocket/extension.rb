module Tana
  module WebSocket
    # A per-message compression extension (RFC 7692) that
    # Tana::Response#accept_websocket takes. This class changes no
    # message; Tana::WebSocket::Deflate is the subclass that does.
    class Extension
      # The value of sec-websocket-extensions in the response.
      #: () -> String
      def response_value
        ""
      end

      # The payload of a message received with the compressed bit, at
      # most max bytes after the change.
      #: (String, Integer) -> String
      def inflate(payload, max)
        payload
      end

      # The payload to send with the compressed bit.
      #: (String) -> String
      def deflate(payload)
        payload
      end

      # Whether a message of this size is sent compressed.
      #: (Integer) -> bool
      def deflate?(length)
        false
      end

      #: () -> void
      def close
        nil
      end
    end
  end
end
