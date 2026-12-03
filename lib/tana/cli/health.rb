require "ipaddr"
require "timeout"
require "tana/client"
require "tana/http1/chunked"

module Tana
  module CLI
    # One request to the health path of a server, for the `tana health`
    # command: HTTP/2, or HTTP/1.1 with http1.
    module Health
      READ_LIMIT = 65_536
      READ_SIZE = 16_384
      HEADER_END = "\r\n\r\n".freeze
      CRLF = "\r\n".freeze

      # True when the server answers the path with status 200 within
      # timeout seconds. unix is the path of a UNIX socket, or nil for
      # TCP to host and port. When tls is true, connects over TLS 1.3
      # with ALPN h2, or http/1.1 when http1 is true.
      def self.check(unix, host, port, path, timeout, tls: false, tls_ca: nil, tls_insecure: false, tls_sni: nil, http1: false)
        return false unless timeout.finite? && timeout > 0

        Timeout.timeout(timeout) do
          io =
            if tls
              tls_socket(host, port, timeout, tls_ca, tls_insecure, tls_sni, http1 ? "http/1.1" : "h2")
            elsif unix
              UNIXSocket.new(unix)
            else
              TCPSocket.new(host, port)
            end
          if http1
            begin
              io.timeout = timeout if io.respond_to?(:timeout=)
              http1_ok?(io, authority(unix, host, port, tls_sni), path)
            ensure
              io.close
            end
          else
            client = Client.new(io, timeout: timeout)
            begin
              client.read_limit = READ_LIMIT
              client.start
              fields = [[":scheme", tls ? "https" : "http"], [":authority", authority(unix, host, port, tls_sni)]]
              response = client.request("GET", path, fields)
              response.complete && response.status == 200
            ensure
              client.close
            end
          end
        end
      rescue Timeout::Error, IOError, SystemCallError, Tana::Error
        false
      rescue StandardError => e
        return false if defined?(OpenSSL::SSL::SSLError) && e.is_a?(OpenSSL::SSL::SSLError)

        raise
      end

      # The Host field of the HTTP/1.1 request.
      def self.authority(unix, host, port, tls_sni)
        return "localhost" if unix

        name = tls_sni || host
        name = "[#{name}]" if name.include?(":")
        "#{name}:#{port}"
      end
      private_class_method :authority

      # Writes a GET with connection: close to io and reads the
      # response, at most READ_LIMIT bytes. True for a complete
      # response with status 200.
      def self.http1_ok?(io, authority, path)
        io.write("GET #{path} HTTP/1.1\r\nhost: #{authority}\r\nconnection: close\r\n\r\n")
        buffer = String.new(encoding: Encoding::BINARY)
        read = [0]
        status = 0
        head_end = 0
        while true
          head_end = buffer.index(HEADER_END)
          while head_end.nil?
            return false unless fill(io, buffer, read)

            head_end = buffer.index(HEADER_END)
          end
          status = status_code(buffer)
          # An interim response (RFC 9110 15.2) comes before the final one.
          break unless status >= 100 && status < 200 && status != 101

          buffer = buffer.byteslice(head_end + 4, buffer.bytesize - head_end - 4)
        end
        return false unless status == 200

        length = -1
        chunked = false
        buffer.byteslice(0, head_end).split(CRLF).drop(1).each do |line|
          colon = line.index(":")
          next if colon.nil?

          name = line.byteslice(0, colon).downcase
          value = line.byteslice(colon + 1, line.bytesize - colon - 1).strip
          if name == "content-length"
            return false unless !value.empty? && value.each_byte.all? { |byte| byte >= 48 && byte <= 57 }

            length = value.to_i
          elsif name == "transfer-encoding"
            return false unless value.downcase == "chunked"

            chunked = true
          end
        end
        body = buffer.byteslice(head_end + 4, buffer.bytesize - head_end - 4)
        if chunked
          decoder = HTTP1::Chunked.new(READ_LIMIT)
          offset = 0
          until decoder.done?
            offset += decoder.feed(body, offset)
            decoder.take_data
            break if decoder.done?
            return false unless fill(io, body, read)
          end
        elsif length >= 0
          while body.bytesize < length
            return false unless fill(io, body, read)
          end
        else
          # The body ends with the connection.
          nil while fill(io, body, read)
          return false if read[0] > READ_LIMIT
        end
        true
      end
      private_class_method :http1_ok?

      # Appends the next bytes of io to buffer. False at the end of the
      # input or past READ_LIMIT bytes in all.
      def self.fill(io, buffer, read)
        chunk = io.readpartial(READ_SIZE)
        read[0] += chunk.bytesize
        return false if read[0] > READ_LIMIT

        buffer << chunk
        true
      rescue EOFError
        false
      end
      private_class_method :fill

      # The status code of the status line at the start of buffer, or 0.
      def self.status_code(buffer)
        return 0 unless buffer.start_with?("HTTP/1.") && buffer.getbyte(8) == 32

        code = buffer.byteslice(9, 3)
        return 0 unless code.bytesize == 3 && code.each_byte.all? { |byte| byte >= 48 && byte <= 57 }

        code.to_i
      end
      private_class_method :status_code

      def self.tls_socket(host, port, timeout, tls_ca, tls_insecure, tls_sni, alpn)
        require "openssl"
        context = OpenSSL::SSL::SSLContext.new
        context.min_version = OpenSSL::SSL::TLS1_3_VERSION
        context.alpn_protocols = [alpn]
        if tls_insecure
          context.verify_mode = OpenSSL::SSL::VERIFY_NONE
        else
          context.verify_mode = OpenSSL::SSL::VERIFY_PEER
          context.verify_hostname = true
          store = OpenSSL::X509::Store.new
          if tls_ca
            store.add_file(tls_ca)
          else
            store.set_default_paths
          end
          context.cert_store = store
        end
        tcp = TCPSocket.new(host, port)
        tcp.timeout = timeout
        ssl = OpenSSL::SSL::SSLSocket.new(tcp, context)
        ssl.sync_close = true
        name = tls_sni || host
        address = ip_address?(name)
        # A server name is never an IP address (RFC 6066 3).
        ssl.hostname = name unless address
        ssl.connect
        ssl.post_connection_check(name) if address && !tls_insecure
        connected = ssl
      ensure
        tcp&.close unless connected
      end
      private_class_method :tls_socket

      def self.ip_address?(name)
        IPAddr.new(name)
        true
      rescue IPAddr::Error
        false
      end
      private_class_method :ip_address?
    end
  end
end
