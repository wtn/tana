require "tana/error"

module Tana
  class Server
    # Parser and socket reader for the HAProxy PROXY protocol v2 binary
    # header (section 2.2 of the PROXY protocol specification). Reads
    # exactly the header and its address/TLV payload without consuming
    # any following application or TLS handshake bytes.
    module ProxyV2
      SIGNATURE = "\x0D\x0A\x0D\x0A\x00\x0D\x0A\x51\x55\x49\x54\x0A".b.freeze
      HEADER_LENGTH = 16
      MAX_PAYLOAD = 4096

      CMD_LOCAL = 0x0
      CMD_PROXY = 0x1

      FAM_UNSPEC = 0x00
      FAM_INET_STREAM = 0x11
      FAM_INET_DGRAM = 0x12
      FAM_INET6_STREAM = 0x21
      FAM_INET6_DGRAM = 0x22
      FAM_UNIX_STREAM = 0x31
      FAM_UNIX_DGRAM = 0x32

      # Reads a PROXY protocol v2 header from io before deadline (monotonic
      # seconds). Returns the client IP address for a PROXY command with an
      # IPv4/IPv6 source, or fallback_address for LOCAL or AF_UNSPEC/AF_UNIX.
      # Raises Tana::Error("PROXY-V2-TIMEOUT", ...) on timeout and
      # Tana::Error("PROXY-V2", ...) on malformed input or early EOF.
      # @rbs return: String?
      def self.read(io, deadline, fallback_address)
        header = read_exact(io, HEADER_LENGTH, deadline)
        raise Error.new("PROXY-V2", "proxy v2: truncated header") if header.nil?

        len = check_header(header)
        payload = len > 0 ? read_exact(io, len, deadline) : ""
        raise Error.new("PROXY-V2", "proxy v2: truncated payload") if payload.nil?

        parse(header, payload, fallback_address)
      end

      #: (String) -> Integer
      def self.check_header(header)
        raise Error.new("PROXY-V2", "proxy v2: short header") if header.bytesize < HEADER_LENGTH
        raise Error.new("PROXY-V2", "proxy v2: invalid signature") unless header.byteslice(0, 12) == SIGNATURE

        ver_cmd = header.getbyte(12)
        raise Error.new("PROXY-V2", "proxy v2: unsupported version") unless (ver_cmd >> 4) == 2

        cmd = ver_cmd & 0x0f
        raise Error.new("PROXY-V2", "proxy v2: unsupported command") unless cmd == CMD_LOCAL || cmd == CMD_PROXY

        len = (header.getbyte(14) << 8) | header.getbyte(15)
        raise Error.new("PROXY-V2", "proxy v2: payload length #{len} exceeds #{MAX_PAYLOAD}") if len > MAX_PAYLOAD

        len
      end

      #: (String, String, String?) -> String?
      def self.parse(header, payload, fallback_address)
        cmd = header.getbyte(12) & 0x0f
        fam = header.getbyte(13)
        return fallback_address if cmd == CMD_LOCAL

        case fam
        when FAM_UNSPEC
          fallback_address
        when FAM_INET_STREAM, FAM_INET_DGRAM
          raise Error.new("PROXY-V2", "proxy v2: short IPv4 address block") if payload.bytesize < 12

          format_ipv4(payload, 0)
        when FAM_INET6_STREAM, FAM_INET6_DGRAM
          raise Error.new("PROXY-V2", "proxy v2: short IPv6 address block") if payload.bytesize < 36

          format_ipv6(payload, 0)
        when FAM_UNIX_STREAM, FAM_UNIX_DGRAM
          raise Error.new("PROXY-V2", "proxy v2: short UNIX address block") if payload.bytesize < 216

          fallback_address
        else
          raise Error.new("PROXY-V2", "proxy v2: unsupported family/protocol 0x#{fam.to_s(16)}")
        end
      end

      #: (String, Integer) -> String
      def self.format_ipv4(bytes, offset)
        "#{bytes.getbyte(offset)}.#{bytes.getbyte(offset + 1)}.#{bytes.getbyte(offset + 2)}.#{bytes.getbyte(offset + 3)}"
      end

      # Canonical RFC 5952 IPv6; collapses ::ffff:a.b.c.d to IPv4.
      #: (String, Integer) -> String
      def self.format_ipv6(bytes, offset)
        mapped = true
        i = 0
        while i < 10
          if bytes.getbyte(offset + i) != 0
            mapped = false
            break
          end
          i += 1
        end
        if mapped && bytes.getbyte(offset + 10) == 0xff && bytes.getbyte(offset + 11) == 0xff
          return format_ipv4(bytes, offset + 12)
        end

        groups = Array.new(8, 0)
        i = 0
        while i < 8
          groups[i] = (bytes.getbyte(offset + (i * 2)) << 8) | bytes.getbyte(offset + (i * 2) + 1)
          i += 1
        end

        best_start = -1
        best_len = 1
        run_start = -1
        run_len = 0
        i = 0
        while i < 8
          if groups[i] == 0
            run_start = i if run_start < 0
            run_len += 1
            if run_len > best_len
              best_start = run_start
              best_len = run_len
            end
          else
            run_start = -1
            run_len = 0
          end
          i += 1
        end

        out = String.new
        i = 0
        while i < 8
          if i == best_start
            out << "::"
            i += best_len
            next
          end
          out << ":" if i > 0 && !out.end_with?(":")
          out << groups[i].to_s(16)
          i += 1
        end
        out
      end

      # @rbs return: String?
      def self.read_exact(io, count, deadline)
        out = String.new(encoding: Encoding::BINARY)
        chunk = String.new(encoding: Encoding::BINARY)
        while out.bytesize < count
          remaining = count - out.bytesize
          result = io.read_nonblock(remaining, chunk, exception: false)
          return nil if result.nil?

          if result == :wait_readable
            left = deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
            raise Error.new("PROXY-V2-TIMEOUT", "proxy v2: header timeout") if left <= 0.0 || !io.wait_readable(left)
          else
            out.append_as_bytes(chunk)
          end
        end
        out
      end
      private_class_method :read_exact
    end
  end
end
