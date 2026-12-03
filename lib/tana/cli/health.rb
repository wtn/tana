require "tana/client"

module Tana
  module CLI
    # One HTTP/2 request to the health path of a server, for the
    # `tana health` command.
    module Health
      # True when the server answers the path with status 200 within
      # timeout seconds. unix is the path of a UNIX socket, or nil for
      # TCP to host and port. When tls is true, connects over TLS 1.3
      # with ALPN h2.
      def self.check(unix, host, port, path, timeout, tls: false, tls_ca: nil, tls_insecure: false, tls_sni: nil)
        client =
          if tls
            tls_client(host, port, timeout, tls_ca, tls_insecure, tls_sni)
          elsif unix
            Client.unix(unix, timeout: timeout)
          else
            Client.tcp(host, port, timeout: timeout)
          end
        begin
          client.start
          client.request("GET", path).status == 200
        ensure
          client.close
        end
      rescue IOError, SystemCallError
        false
      rescue StandardError => e
        return false if defined?(OpenSSL::SSL::SSLError) && e.is_a?(OpenSSL::SSL::SSLError)

        raise
      end

      def self.tls_client(host, port, timeout, tls_ca, tls_insecure, tls_sni)
        require "openssl"
        context = OpenSSL::SSL::SSLContext.new
        context.min_version = OpenSSL::SSL::TLS1_3_VERSION
        context.alpn_protocols = ["h2"]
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
        ssl.hostname = tls_sni || host unless tls_insecure
        ssl.connect
        Client.new(ssl, timeout: timeout)
      end
      private_class_method :tls_client
    end
  end
end
