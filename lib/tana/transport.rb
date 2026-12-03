require "tana/fields"

module Tana
  # The calls that Tana::Body, Tana::Response and
  # Tana::WebSocket::Connection make on the transport of one request.
  # A transport is a subclass that overrides these methods.
  class Transport
    #: () -> bool
    def cancelled?
      false
    end

    #: () -> bool
    def draining?
      false
    end

    #: () -> String?
    def read
      nil
    end

    #: (Float) -> Integer
    def wait(seconds)
      0
    end

    #: () -> void
    def wake
      nil
    end

    #: (String, Integer) -> Integer
    def send_some(bytes, offset)
      0
    end

    # True when send_some cannot write from the calling thread and must
    # be flushed on the owning reactor thread.
    #: () -> bool
    def deferred_send?
      false
    end

    # Runs the block on the owning thread so deferred writes can flush.
    #: () { () -> void } -> void
    def flush_deferred
      yield
      nil
    end

    #: () -> Fields?
    def trailers
      nil
    end

    #: (Fields) -> void
    def send_websocket(fields)
      send_head(200, fields, false)
    end

    #: (Integer, Fields, bool) -> void
    def send_head(status, fields, end_stream)
      nil
    end

    #: (String, bool) -> void
    def send_data(bytes, end_stream)
      nil
    end

    #: (Integer, Fields, String) -> void
    def send_response(status, fields, body)
      nil
    end

    # Optional file streaming path (e.g. cleartext HTTP/1.1). Returns true
    # when handled.
    #: (Integer, Fields, File, Integer, Integer) -> bool
    def send_file_stream(_status, _fields, _file, _offset, _length)
      false
    end

    #: (Fields) -> void
    def send_trailers(fields)
      nil
    end

    #: (Integer) -> void
    def reset(code)
      nil
    end

    #: () -> void
    def run
      nil
    end

    #: () -> void
    def refuse
      nil
    end
  end
end
