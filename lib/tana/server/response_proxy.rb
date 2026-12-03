module Tana
  class Server
    # Shared forwarding mixin for response wrappers (Compress, Static) so
    # callbacks, WebSocket upgrades, SSE, and send_file keep exact
    # Tana::Response signatures.
    module ResponseProxy
      def status
        @response.status
      end

      def status=(value)
        @response.status = value
      end

      def fields
        @response.fields
      end

      def written
        @response.written
      end

      def [](name)
        @response[name]
      end

      def []=(name, value)
        @response[name] = value
      end

      def add(name, value)
        @response.add(name, value)
      end

      def set_cookie(name, value, **options)
        @response.set_cookie(name, value, **options)
      end

      def delete_cookie(name, **options)
        @response.delete_cookie(name, **options)
      end

      def trailers
        @response.trailers
      end

      def informational(status, fields)
        @response.informational(status, fields)
      end

      def write(bytes)
        @response.write(bytes)
      end

      def finish
        @response.finish
      end

      def deliver(body)
        @response.deliver(body)
      end

      def hijackable?
        @response.hijackable?
      end

      def hijack(unread)
        @response.hijack(unread)
      end

      def head_sent?
        @response.head_sent?
      end

      def finished?
        @response.finished?
      end

      def cancelled?
        @response.cancelled?
      end

      def draining?
        @response.draining?
      end

      def on_finish(*args, &block)
        @response.on_finish(*args, &block)
      end

      def send_file(*args, **kwargs)
        @response.send_file(*args, **kwargs)
      end

      def send_file_body(file, offset, length)
        @response.send_file_body(file, offset, length)
      end

      def sse(&block)
        @response.sse(&block)
      end

      def websocket
        @response.websocket
      end

      def websocket_timeouts(idle, pong, close)
        @response.websocket_timeouts(idle, pong, close)
      end

      def websocket_max_pending_bytes=(bytes)
        @response.websocket_max_pending_bytes = bytes
      end

      def accept_websocket(*args, **kwargs)
        @response.accept_websocket(*args, **kwargs)
      end

      def start_websocket(*args, **kwargs)
        @response.start_websocket(*args, **kwargs)
      end
    end
  end
end
