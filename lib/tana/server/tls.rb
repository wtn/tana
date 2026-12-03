require "openssl"
require "socket"
require "tana/request"
require "tana/server"
require "tana/server/tls/listener"
require "tana/server/tls/socket"

module Tana
  class Server
    # HTTP/2 over TLS (RFC 9113 3.2 and 9.2). The TLS library is the
    # openssl gem on CRuby and the openssl package on Spinel. The
    # policy entries are in docs/policy/tls.md.
    module TLS
      BEGIN_CERTIFICATE = "-----BEGIN CERTIFICATE-----".freeze
      END_CERTIFICATE = "-----END CERTIFICATE-----".freeze
      H2 = "h2".freeze
      HTTP11 = "http/1.1".freeze
      PEER_NONE = 0
      PEER_VERIFIED = 1
      PEER_REJECTED = -1

      # The pins of a context on Spinel. CRuby keeps them in the context.
      PINNED_MUTEX = Mutex.new
      PINNED_CONTEXTS = []
      PINNED_DERS = []

      def self.align_protocol(context, config)
        protocol = config.protocol
        return unless protocol == :h1 || protocol == :h2
        return if context.frozen?

        alpn(context, protocol)
      end

      # By default, makes the context select the ALPN protocol "h2" (RFC 9113 3.2),
      # or "http/1.1" for a client that offers no "h2": the connection
      # then gets what an HTTP/1.x connection gets on a cleartext
      # listener, a WebSocket upgrade or a 426. A client that offers
      # neither gets the no_application_protocol alert (RFC 7301 3.2).
      # A client that sends no ALPN extension is served by its first
      # bytes, as on a cleartext listener.
      #: (OpenSSL::SSL::SSLContext, ?Symbol?) -> OpenSSL::SSL::SSLContext
      def self.alpn(context, protocol = nil)
        context.alpn_select_cb = lambda do |protocols|
          next H2 if protocol != :h1 && protocols.include?(H2)
          next HTTP11 if protocol != :h2 && protocols.include?(HTTP11)

          raise OpenSSL::SSL::SSLError, "no supported protocol in the ALPN offer"
        end
        context
      end

      # Yields each PEM certificate found in text.
      #: (String, String) { (OpenSSL::X509::Certificate) -> void } -> void
      def self.each_certificate(pem, rule)
        found = false
        offset = 0
        while true
          start = pem.index(BEGIN_CERTIFICATE, offset)
          break if start.nil?

          finish = pem.index(END_CERTIFICATE, start)
          raise Error.new(rule, "tls: a certificate with no end line") if finish.nil?

          offset = finish + END_CERTIFICATE.bytesize
          found = true
          yield OpenSSL::X509::Certificate.new(pem.byteslice(start, offset - start))
        end
        raise Error.new(rule, "tls: no certificate in the PEM text") unless found
      end

      # A context for a listener. certificates is the PEM text of the
      # certificate of the server, followed by the certificates of its
      # chain, and key is the PEM text of the private key. The context
      # takes TLS 1.3 alone and selects ALPN h2 (or http/1.1).
      #
      # When client_ca or client_cert is given, the listener requires
      # mutual TLS (mTLS): client_ca holds trusted root/CA PEM certs,
      # and client_cert holds pinned client public PEM certs.
      #: (String, String, ?client_ca: String?, ?client_cert: String?, ?protocol: Symbol?) -> OpenSSL::SSL::SSLContext
      def self.context(certificates, key, client_ca: nil, client_cert: nil, protocol: nil)
        context = OpenSSL::SSL::SSLContext.new
        context.min_version = OpenSSL::SSL::TLS1_3_VERSION
        context.max_early_data = 0 if context.respond_to?(:max_early_data=)
        chain = []
        each_certificate(certificates, "TLS-CERTIFICATE") { |cert| chain << cert }

        context.add_certificate(chain[0], OpenSSL::PKey.read(key))
        context.extra_chain_cert = chain.drop(1) if chain.length > 1

        if !client_ca.nil? || !client_cert.nil?
          store = OpenSSL::X509::Store.new
          unless client_ca.nil?
            each_certificate(client_ca, "TLS-CLIENT-CA") { |cert| store.add_cert(cert) }
          end
          pinned_ders = nil
          unless client_cert.nil?
            pinned_ders = []
            each_certificate(client_cert, "TLS-CLIENT-CERT") do |cert|
              pinned_ders << cert.to_der
              store.add_cert(cert) if client_ca.nil?
            end
            if client_ca.nil? && defined?(OpenSSL::X509::V_FLAG_PARTIAL_CHAIN) && store.respond_to?(:flags=)
              store.flags = OpenSSL::X509::V_FLAG_PARTIAL_CHAIN
            end
          end
          context.cert_store = store
          context.instance_variable_set(:@tana_trust, [store, client_ca&.dup&.freeze]) if RUBY_ENGINE == "ruby"
          context.verify_mode = OpenSSL::SSL::VERIFY_PEER | OpenSSL::SSL::VERIFY_FAIL_IF_NO_PEER_CERT
          register_pinned_client_certs(context, pinned_ders) unless pinned_ders.nil?
        end

        alpn(context, protocol)
      end

      # Installs SNI host-to-context selection on default_context.
      # hosts maps lowercase hostnames (exact "api.example.com" or
      # single-label wildcard "*.example.com") to OpenSSL::SSL::SSLContext
      # instances. Unmatched or missing SNI falls back to default_context.
      #: (OpenSSL::SSL::SSLContext, Hash[String, OpenSSL::SSL::SSLContext]) -> OpenSSL::SSL::SSLContext
      def self.sni(default_context, hosts)
        unless default_context.respond_to?(:servername_cb=)
          raise Error.new("TLS-SNI", "tls: SNI servername_cb is not supported by this OpenSSL runtime")
        end

        exact = {}
        wildcards = {}
        hosts.each do |pattern, ctx|
          unless ctx.verify_mode == default_context.verify_mode &&
              ctx.ca_file == default_context.ca_file && ctx.ca_path == default_context.ca_path &&
              same_verify_settings?(ctx, default_context) &&
              pins(ctx) == pins(default_context)
            raise Error.new("TLS-SNI", "tls: SNI contexts must share the listener's client authentication policy")
          end
          key = pattern.downcase
          if key.start_with?("*.") && key.bytesize > 2
            wildcards[key.byteslice(1, key.bytesize - 1)] = ctx
          else
            exact[key] = ctx
          end
        end
        # The listener can restrict ALPN after SNI has been configured.
        if default_context.alpn_select_cb
          hosts.each_value do |host|
            next if host.equal?(default_context) || host.frozen?

            host.alpn_select_cb = lambda { |protocols| default_context.alpn_select_cb.call(protocols) }
          end
        end
        # TLS 1.3 can resume before the SNI callback selects a host.
        default_context.options |= OpenSSL::SSL::OP_NO_TICKET
        default_context.session_cache_mode = OpenSSL::SSL::SSLContext::SESSION_CACHE_SERVER | OpenSSL::SSL::SSLContext::SESSION_CACHE_NO_INTERNAL
        default_context.servername_cb = proc do |_ssl, hostname|
          next default_context if hostname.nil? || hostname.empty?

          lower = hostname.downcase
          found = exact[lower]
          next found unless found.nil?

          dot = lower.index(".")
          if !dot.nil? && dot > 0
            suffix = lower.byteslice(dot, lower.bytesize - dot)
            found = wildcards[suffix]
            next found unless found.nil?
          end
          default_context
        end
        default_context
      end

      #: (OpenSSL::SSL::SSLContext, Array[String]) -> void
      def self.register_pinned_client_certs(context, ders)
        if RUBY_ENGINE == "ruby"
          context.instance_variable_set(:@tana_pins, ders)
          return
        end
        PINNED_MUTEX.synchronize do
          PINNED_CONTEXTS << context
          PINNED_DERS << ders
        end
        nil
      end

      # True when the two contexts have the same verify_callback and
      # verify_depth. The OpenSSL package of Spinel defines neither
      # reader, and a context there has neither setting.
      #: (OpenSSL::SSL::SSLContext, OpenSSL::SSL::SSLContext) -> bool
      def self.same_verify_settings?(one, other)
        unless one.cert_store.equal?(other.cert_store)
          return false unless RUBY_ENGINE == "ruby"

          a = one.instance_variable_get(:@tana_trust)
          b = other.instance_variable_get(:@tana_trust)
          return false unless a && b && a.first.equal?(one.cert_store) && b.first.equal?(other.cert_store) && a.last == b.last
        end
        return true unless one.respond_to?(:verify_callback) && one.respond_to?(:verify_depth)

        one.verify_callback.equal?(other.verify_callback) && one.verify_depth == other.verify_depth
      end

      #: (OpenSSL::SSL::SSLContext) -> Array[String]?
      def self.pins(context)
        return context.instance_variable_get(:@tana_pins) if RUBY_ENGINE == "ruby"

        PINNED_MUTEX.synchronize do
          index = PINNED_CONTEXTS.rindex(context)
          index && PINNED_DERS[index]
        end
      end

      #: (OpenSSL::SSL::SSLContext, OpenSSL::X509::Certificate) -> bool
      def self.peer_pin_ok?(context, peer)
        ders = pins(context)
        ders.nil? || ders.include?(peer.to_der)
      end

      #: (OpenSSL::SSL::SSLContext) -> bool
      def self.client_auth_required?(context)
        mode = context.verify_mode
        return false if mode.nil?

        need = OpenSSL::SSL::VERIFY_PEER | OpenSSL::SSL::VERIFY_FAIL_IF_NO_PEER_CERT
        (mode & need) == need
      end

      # Checks client certificate authentication after a completed TLS
      # handshake. Returns PEER_NONE for one-way TLS, PEER_VERIFIED for
      # an authenticated client cert, or PEER_REJECTED if the required
      # peer cert is absent or fails pinning.
      #: (OpenSSL::SSL::SSLSocket, OpenSSL::SSL::SSLContext) -> Integer
      def self.verify_peer(ssl, context)
        return PEER_NONE unless client_auth_required?(context)

        peer = ssl.peer_cert
        return PEER_REJECTED if peer.nil?
        return PEER_REJECTED unless peer_pin_ok?(context, peer)

        PEER_VERIFIED
      end

      # Adds a TLS listener to the server. Returns the port, which is
      # the port the system chose when port is 0. When proxy_protocol is
      # true, each accepted connection reads a PROXY protocol v2 header
      # before the TLS handshake.
      #: (Server, String, Integer, OpenSSL::SSL::SSLContext, ?proxy_protocol: bool) -> Integer
      def self.listen(server, host, port, context, proxy_protocol: false)
        socket = TCPServer.new(host, port)
        server.add_listener(Listener.new(server, socket, context, proxy_protocol: proxy_protocol))
        socket.local_address.ip_port
      end
    end
  end
end
