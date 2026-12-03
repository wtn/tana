module Tana
  class Server
    module RequestLog
      # Escapes control characters (C0, DEL, C1) and invalid UTF-8 bytes for
      # single-line error logs while preserving printable ASCII and valid UTF-8.
      #: (String) -> String
      def self.escape_log_line(value)
        len = value.bytesize
        i = 0
        while i < len
          b = value.getbyte(i)
          break if b < 0x20 || b >= 0x7f

          i += 1
        end
        return value if i == len

        out = String.new(encoding: Encoding::BINARY, capacity: len + 8)
        out.append_as_bytes(value.byteslice(0, i)) if i > 0
        while i < len
          b = value.getbyte(i)
          if b == 0x0a
            out << "\\n"
            i += 1
          elsif b == 0x0d
            out << "\\r"
            i += 1
          elsif b == 0x09
            out << "\\t"
            i += 1
          elsif b < 0x20 || b == 0x7f
            out << "\\x"
            out << "0" if b < 16
            out << b.to_s(16)
            i += 1
          elsif b < 0x80
            out << b
            i += 1
          else
            seq = valid_utf8_sequence(value, i, len)
            if seq > 0 && !(seq == 2 && b == 0xc2 && value.getbyte(i + 1) <= 0x9f)
              out.append_as_bytes(value.byteslice(i, seq))
              i += seq
            else
              out << "\\x"
              out << b.to_s(16)
              i += 1
            end
          end
        end
        out.force_encoding(Encoding::UTF_8)
      end

      # Returns the byte length (2..4) of a valid UTF-8 sequence at pos, or 0.
      #: (String, Integer, Integer) -> Integer
      def self.valid_utf8_sequence(value, pos, len)
        b0 = value.getbyte(pos)
        if b0 >= 0xc2 && b0 <= 0xdf
          return 0 if pos + 1 >= len

          b1 = value.getbyte(pos + 1)
          return (b1 >= 0x80 && b1 <= 0xbf) ? 2 : 0
        elsif b0 >= 0xe0 && b0 <= 0xef
          return 0 if pos + 2 >= len

          b1 = value.getbyte(pos + 1)
          b2 = value.getbyte(pos + 2)
          return 0 if b2 < 0x80 || b2 > 0xbf
          return 0 if b0 == 0xe0 && (b1 < 0xa0 || b1 > 0xbf)
          return 0 if b0 == 0xed && (b1 < 0x80 || b1 > 0x9f)
          return (b1 >= 0x80 && b1 <= 0xbf) ? 3 : 0
        elsif b0 >= 0xf0 && b0 <= 0xf4
          return 0 if pos + 3 >= len

          b1 = value.getbyte(pos + 1)
          b2 = value.getbyte(pos + 2)
          b3 = value.getbyte(pos + 3)
          return 0 if b2 < 0x80 || b2 > 0xbf || b3 < 0x80 || b3 > 0xbf
          return 0 if b0 == 0xf0 && (b1 < 0x90 || b1 > 0xbf)
          return 0 if b0 == 0xf4 && (b1 < 0x80 || b1 > 0x8f)
          return (b1 >= 0x80 && b1 <= 0xbf) ? 4 : 0
        end
        0
      end

      # HTTP/1 upgrades appear to the app as extended CONNECT requests.
      #: (Integer, Integer, Float, Integer, Request, Response, ?Float) -> void
      def finished(connection_id, stream_id, started_at, reset_code, request, response, queue_seconds = 0.0)
        @counters.request_finished(connection_id)
        return unless @config.request_timing?

        seconds = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started_at
        @counters.observe(seconds, queue_seconds, connection_id) if @config.latency_histograms?
        return unless @config.access_log

        status = response.head_sent? ? response.status : 0
        status = 101 if response.websocket
        method = request.websocket? ? "GET" : request.request_method
        log_request(connection_id, stream_id, seconds, reset_code, method, request, status, response.written, queue_seconds)
      end

      # HTTP/2 counts the final head and DATA accepted by the engine.
      # @rbs return: void
      def stream_finished(connection_id, transport, request, queue_seconds = 0.0)
        @counters.request_finished(connection_id)
        return unless @config.request_timing?

        seconds = Process.clock_gettime(Process::CLOCK_MONOTONIC) - transport.started_at
        @counters.observe(seconds, queue_seconds, connection_id) if @config.latency_histograms?
        return unless @config.access_log

        log_request(
          connection_id, transport.stream_id, seconds, transport.reset_code,
          request.request_method, request, transport.response_status, transport.response_bytes, queue_seconds,
        )
      end

      private

      #: (Integer, Integer, Float, Integer, String, Request, Integer, Integer, Float) -> void
      def log_request(connection_id, stream_id, seconds, reset_code, method, request, status, bytes, queue_seconds)
        address = request.remote_address || "-"
        logged_target = @config.access_log_query ? request.target : request.path
        if @config.access_log_format == :json
          @config.access_log.log(
            "{\"connection\":#{connection_id},\"stream\":#{stream_id}," \
            "\"address\":\"#{escape_json_string(address)}\",\"method\":\"#{escape_json_string(method)}\"," \
            "\"target\":\"#{escape_json_string(logged_target)}\",\"status\":#{status},\"bytes\":#{bytes}," \
            "\"queue\":#{queue_seconds.round(6)},\"seconds\":#{seconds.round(6)},\"reset\":#{reset_code}}\n",
          )
        else
          @config.access_log.log(
            "connection=#{connection_id} stream=#{stream_id} address=#{escape_log_token(address)} " \
            "#{escape_log_token(method)} #{escape_log_token(logged_target)} status=#{status} bytes=#{bytes} " \
            "queue=#{queue_seconds.round(6)} seconds=#{seconds.round(6)} reset=#{reset_code}\n",
          )
        end
      rescue StandardError => e
        error(e, "access log")
      end

      # Escapes quotes, backslashes, control bytes, and invalid UTF-8 bytes
      # while preserving valid multibyte UTF-8 characters.
      #: (String) -> String
      def escape_json_string(value)
        len = value.bytesize
        i = 0
        while i < len
          b = value.getbyte(i)
          break if b < 0x20 || b == 0x22 || b == 0x5c || b >= 0x7f

          i += 1
        end
        return value if i == len

        out = String.new(encoding: Encoding::BINARY, capacity: len + 8)
        out.append_as_bytes(value.byteslice(0, i)) if i > 0
        while i < len
          b = value.getbyte(i)
          if b == 0x22
            out << "\\\""
            i += 1
          elsif b == 0x5c
            out << "\\\\"
            i += 1
          elsif b == 0x0a
            out << "\\n"
            i += 1
          elsif b == 0x0d
            out << "\\r"
            i += 1
          elsif b == 0x09
            out << "\\t"
            i += 1
          elsif b < 0x20 || b == 0x7f
            out << "\\u00"
            out << "0" if b < 16
            out << b.to_s(16)
            i += 1
          elsif b < 0x80
            out << b
            i += 1
          else
            seq = RequestLog.valid_utf8_sequence(value, i, len)
            if seq > 0
              out.append_as_bytes(value.byteslice(i, seq))
              i += seq
            else
              out << "\\u00"
              out << b.to_s(16)
              i += 1
            end
          end
        end
        out.force_encoding(Encoding::UTF_8)
      end

      module_function :escape_json_string

      # Escapes control characters, spaces, backslashes, and non-ASCII bytes in access log tokens.
      #: (String) -> String
      def escape_log_token(value)
        len = value.bytesize
        i = 0
        while i < len
          b = value.getbyte(i)
          break if b <= 0x20 || b >= 0x7f || b == 0x5c

          i += 1
        end
        return value if i == len

        out = String.new(encoding: Encoding::BINARY, capacity: len + 8)
        out.append_as_bytes(value.byteslice(0, i)) if i > 0
        while i < len
          b = value.getbyte(i)
          if b <= 0x20 || b >= 0x7f || b == 0x5c
            out << "\\x"
            out << "0" if b < 16
            out << b.to_s(16)
          else
            out << b
          end
          i += 1
        end
        out
      end
    end
  end
end
