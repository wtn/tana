require "tana/error"

module Tana
  # Server-Sent Events stream (WHATWG HTML 9.2) over a Tana::Response.
  # Formats each event into a single buffer so every event leaves as one
  # HTTP/2 DATA frame or one HTTP/1.1 chunk.
  class SSE
    CONTENT_TYPE = "text/event-stream; charset=utf-8".freeze
    CACHE_CONTROL = "no-cache".freeze
    ACCEL_BUFFERING = "no".freeze
    HEADER_CONTENT_TYPE = "content-type".freeze
    HEADER_CACHE_CONTROL = "cache-control".freeze
    HEADER_ACCEL_BUFFERING = "x-accel-buffering".freeze
    LAST_EVENT_ID = "last-event-id".freeze
    EMPTY = "".freeze
    EVENT_PREFIX = "event: ".freeze
    ID_PREFIX = "id: ".freeze
    RETRY_PREFIX = "retry: ".freeze
    DATA_PREFIX = "data: ".freeze
    COMMENT_PREFIX = ": ".freeze
    EMPTY_COMMENT = ":\n".freeze
    LF = "\n".freeze

    #: (Response) -> void
    def initialize(response)
      raise Error.new("RESPONSE-HEAD-SENT", "sse after the response head was sent") if response.head_sent?

      @response = response
      @buffer = String.new(encoding: Encoding::BINARY, capacity: 256)
      @closed = false
      response[HEADER_CONTENT_TYPE] = CONTENT_TYPE if response[HEADER_CONTENT_TYPE].nil?
      response[HEADER_CACHE_CONTROL] = CACHE_CONTROL if response[HEADER_CACHE_CONTROL].nil?
      response[HEADER_ACCEL_BUFFERING] = ACCEL_BUFFERING if response[HEADER_ACCEL_BUFFERING].nil?
      response.write(EMPTY)
    end

    # Sends one SSE event. Multiline data is split on CRLF, LF, or CR
    # into consecutive data: lines.
    #: (String, ?event: String?, ?id: String?, ?retry_ms: Integer?) -> void
    def event(data, event: nil, id: nil, retry_ms: nil)
      raise Error.new("SSE-CLOSED", "sse: write after close") if closed?

      @buffer.clear
      unless event.nil?
        check_line(event, "event", false)
        @buffer << EVENT_PREFIX
        @buffer.append_as_bytes(event) << LF
      end
      unless id.nil?
        check_line(id, "id", true)
        @buffer << ID_PREFIX
        @buffer.append_as_bytes(id) << LF
      end
      unless retry_ms.nil?
        raise Error.new("SSE-RETRY", "sse: retry_ms must be non-negative") unless retry_ms.is_a?(Integer) && retry_ms >= 0

        @buffer << RETRY_PREFIX << retry_ms.to_s << LF
      end
      append_prefixed(@buffer, DATA_PREFIX, data)
      @buffer << LF
      write_buffer
    end

    # Sends an SSE comment line (typically used as a keep-alive heartbeat).
    #: (?String) -> void
    def comment(text = EMPTY)
      raise Error.new("SSE-CLOSED", "sse: write after close") if closed?

      @buffer.clear
      if text.empty?
        @buffer << EMPTY_COMMENT
      else
        append_prefixed(@buffer, COMMENT_PREFIX, text)
      end
      write_buffer
    end

    # Sends a standalone retry reconnection interval in milliseconds.
    #: (Integer) -> void
    def retry(milliseconds)
      raise Error.new("SSE-CLOSED", "sse: write after close") if closed?
      raise Error.new("SSE-RETRY", "sse: retry_ms must be non-negative") unless milliseconds.is_a?(Integer) && milliseconds >= 0

      @buffer.clear
      @buffer << RETRY_PREFIX << milliseconds.to_s << LF << LF
      write_buffer
    end

    # True when the peer has disconnected or reset the stream.
    #: () -> bool
    def cancelled?
      @response.cancelled?
    end

    #: () -> bool
    def draining?
      @response.draining?
    end

    #: () -> bool
    def closed?
      @closed || @response.finished?
    end

    #: () -> void
    def close
      return if @closed

      @closed = true
      @response.finish unless @response.finished?
    end

    private

    #: () -> void
    def write_buffer
      @buffer.force_encoding(Encoding::UTF_8)
      valid = @buffer.valid_encoding?
      @buffer.force_encoding(Encoding::BINARY)
      raise Error.new("SSE-FIELD", "sse: invalid UTF-8") unless valid

      @response.write(@buffer)
    end

    #: (String, String, bool) -> void
    def check_line(value, label, reject_nul)
      i = 0
      len = value.bytesize
      while i < len
        byte = value.getbyte(i)
        if byte == 0x0a || byte == 0x0d || (reject_nul && byte == 0x00)
          raise Error.new("SSE-FIELD", "sse: #{label} contains a disallowed byte at #{i}")
        end
        i += 1
      end
    end

    #: (String, String, String) -> void
    def append_prefixed(out, prefix, text)
      len = text.bytesize
      if len == 0
        out << prefix << LF
        return
      end

      start = 0
      i = 0
      while i < len
        byte = text.getbyte(i)
        if byte == 0x0a || byte == 0x0d
          out << prefix
          out.append_as_bytes(text.byteslice(start, i - start)) if i > start
          out << LF
          i += 1 if byte == 0x0d && i + 1 < len && text.getbyte(i + 1) == 0x0a
          i += 1
          start = i
          if start == len
            out << prefix << LF
            return
          end
        else
          i += 1
        end
      end
      out << prefix
      out.append_as_bytes(text.byteslice(start, len - start)) if len > start
      out << LF
    end
  end
end
