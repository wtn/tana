require "test_helper"
require "support/tls_helper"
require "socket"
require "tana/client"
require "tana/cli/command"
require "tana/server"
require "tana/server/http1"
require "tana/server/proxy"
require "tana/server/reactor"
require "tana/server/tls"

class TestServerMTLS < Minitest::Test
  include TanaTest
  include TLSTest

  class App
    def call(request, response)
      response.deliver("scheme=#{request.hop_scheme} address=#{request.remote_address}")
    end
  end

  def self.client_pems
    @client_pems ||= begin
      trusted_ca_key = OpenSSL::PKey::EC.generate("prime256v1")
      trusted_ca = TLSTest.certificate("/CN=Trusted Proxy CA", trusted_ca_key, nil, nil, true)

      proxy_a_key = OpenSSL::PKey::EC.generate("prime256v1")
      proxy_a = TLSTest.certificate("/CN=proxy-a.internal", proxy_a_key, trusted_ca, trusted_ca_key, false)

      proxy_b_key = OpenSSL::PKey::EC.generate("prime256v1")
      proxy_b = TLSTest.certificate("/CN=proxy-b.internal", proxy_b_key, trusted_ca, trusted_ca_key, false)

      rogue_ca_key = OpenSSL::PKey::EC.generate("prime256v1")
      rogue_ca = TLSTest.certificate("/CN=Rogue CA", rogue_ca_key, nil, nil, true)

      rogue_key = OpenSSL::PKey::EC.generate("prime256v1")
      rogue = TLSTest.certificate("/CN=rogue.example", rogue_key, rogue_ca, rogue_ca_key, false)

      self_a_key = OpenSSL::PKey::EC.generate("prime256v1")
      self_a = TLSTest.certificate("/CN=self-a.internal", self_a_key, nil, nil, false)

      self_b_key = OpenSSL::PKey::EC.generate("prime256v1")
      self_b = TLSTest.certificate("/CN=self-b.internal", self_b_key, nil, nil, false)

      {
        trusted_ca_pem: trusted_ca.to_pem,
        proxy_a: { cert: proxy_a, key: proxy_a_key, pem: proxy_a.to_pem, key_pem: proxy_a_key.to_pem },
        proxy_b: { cert: proxy_b, key: proxy_b_key, pem: proxy_b.to_pem, key_pem: proxy_b_key.to_pem },
        rogue: { cert: rogue, key: rogue_key, pem: rogue.to_pem, key_pem: rogue_key.to_pem },
        self_a: { cert: self_a, key: self_a_key, pem: self_a.to_pem, key_pem: self_a_key.to_pem },
        self_b: { cert: self_b, key: self_b_key, pem: self_b.to_pem, key_pem: self_b_key.to_pem },
      }
    end
  end

  def client_pems
    TestServerMTLS.client_pems
  end

  def setup
    @servers = []
    @sockets = []
  end

  def teardown
    @sockets.each do |socket|
      socket.close
    rescue IOError, OpenSSL::SSL::SSLError
      nil
    end
    @servers.each { |server| server.stop(1.0) }
  end

  def start_server(context, proxy: nil, http1: false, reactor: false, proxy_protocol: false)
    config = Tana::Server::Config.new
    config.preface_timeout = 1.0
    config.proxy = proxy if proxy
    if reactor
      server = Tana::Server::Reactor.new(App.new, config)
      port = server.listen_tls("127.0.0.1", 0, context, proxy_protocol: proxy_protocol)
    else
      server = Tana::Server.new(App.new, config)
      Tana::Server::HTTP1.enable(server) if http1
      port = Tana::Server::TLS.listen(server, "127.0.0.1", 0, context, proxy_protocol: proxy_protocol)
    end
    server.start
    @servers << server
    [server, port]
  end

  def connect_mtls(port, cert: nil, key: nil, alpn: ["h2"])
    ctx = OpenSSL::SSL::SSLContext.new
    ctx.verify_mode = OpenSSL::SSL::VERIFY_PEER
    store = OpenSSL::X509::Store.new
    store.add_cert(certificates[:ca])
    ctx.cert_store = store
    ctx.alpn_protocols = alpn if alpn
    ctx.add_certificate(cert, key) if cert && key
    raw = TCPSocket.new("127.0.0.1", port)
    raw.timeout = 5.0
    ssl = OpenSSL::SSL::SSLSocket.new(raw, ctx)
    ssl.hostname = "localhost"
    ssl.sync_close = true
    @sockets << ssl
    ssl.connect
    ssl
  end

  def assert_handshake_rejected(server, port, cert: nil, key: nil)
    before = server.counters.event("tls.handshake_failed")
    rejected = false
    begin
      ssl = connect_mtls(port, cert: cert, key: key)
      # In TLS 1.3, server alert after ClientFinished may surface on first read.
      data = ssl.read(1)
      rejected = data.nil?
    rescue OpenSSL::SSL::SSLError, IOError, SystemCallError
      rejected = true
    end
    assert rejected, "expected TLS handshake or connection to be rejected"
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 2.0
    sleep(0.02) while server.counters.event("tls.handshake_failed") == before &&
                      Process.clock_gettime(Process::CLOCK_MONOTONIC) < deadline
    assert_equal before + 1, server.counters.event("tls.handshake_failed")
  end

  def test_context_rejects_invalid_client_ca_and_client_cert
    pems = certificates
    err = assert_raises(Tana::Error) do
      Tana::Server::TLS.context(pems[:chain], pems[:key], client_ca: "not a pem")
    end
    assert_equal "TLS-CLIENT-CA", err.rule

    err = assert_raises(Tana::Error) do
      Tana::Server::TLS.context(pems[:chain], pems[:key], client_cert: "not a pem")
    end
    assert_equal "TLS-CLIENT-CERT", err.rule
  end

  def test_client_ca_accepts_trusted_and_rejects_missing_or_rogue
    pems = certificates
    ctx = Tana::Server::TLS.context(pems[:chain], pems[:key], client_ca: client_pems[:trusted_ca_pem])
    server, port = start_server(ctx)

    ssl = connect_mtls(port, cert: client_pems[:proxy_a][:cert], key: client_pems[:proxy_a][:key])
    one = Tana::Client.new(ssl, timeout: 5.0)
    one.start
    response = one.request("GET", "/ok")
    assert_equal 200, response.status
    assert_equal "scheme=https address=127.0.0.1", response.body

    assert_handshake_rejected(server, port)
    assert_handshake_rejected(server, port, cert: client_pems[:rogue][:cert], key: client_pems[:rogue][:key])
    assert_equal 1, server.counters.connections_total
  end

  def test_client_cert_pinning_with_ca_rejects_other_cert_from_same_ca
    pems = certificates
    ctx = Tana::Server::TLS.context(
      pems[:chain],
      pems[:key],
      client_ca: client_pems[:trusted_ca_pem],
      client_cert: client_pems[:proxy_a][:pem],
    )
    server, port = start_server(ctx)

    ssl = connect_mtls(port, cert: client_pems[:proxy_a][:cert], key: client_pems[:proxy_a][:key])
    one = Tana::Client.new(ssl, timeout: 5.0)
    one.start
    assert_equal 200, one.request("GET", "/pinned").status

    assert_handshake_rejected(server, port, cert: client_pems[:proxy_b][:cert], key: client_pems[:proxy_b][:key])
    assert_equal 1, server.counters.connections_total
  end

  def test_client_cert_pinning_alone_for_self_signed_and_rotation
    pems = certificates
    ctx = Tana::Server::TLS.context(
      pems[:chain],
      pems[:key],
      client_cert: client_pems[:self_a][:pem] + client_pems[:proxy_a][:pem],
    )
    server, port = start_server(ctx)

    ssl_a = connect_mtls(port, cert: client_pems[:self_a][:cert], key: client_pems[:self_a][:key])
    one_a = Tana::Client.new(ssl_a, timeout: 5.0)
    one_a.start
    assert_equal 200, one_a.request("GET", "/self").status

    ssl_p = connect_mtls(port, cert: client_pems[:proxy_a][:cert], key: client_pems[:proxy_a][:key])
    one_p = Tana::Client.new(ssl_p, timeout: 5.0)
    one_p.start
    assert_equal 200, one_p.request("GET", "/leaf").status

    assert_handshake_rejected(server, port, cert: client_pems[:self_b][:cert], key: client_pems[:self_b][:key])
    assert_handshake_rejected(server, port, cert: client_pems[:proxy_b][:cert], key: client_pems[:proxy_b][:key])
    assert_equal 2, server.counters.connections_total
  end

  def test_proxy_trust_unit_for_tls_verified
    proxy = Tana::Server::Proxy.new(Tana::Server::Proxy::FORWARDED, [], tls: true)
    assert proxy.tls?

    block = Tana::HTTP2::HPACK::Block.new
    block.add_strings("forwarded", "for=203.0.113.42")
    fields = Tana::Fields.new(block)

    assert_equal "198.51.100.9", proxy.client_address("198.51.100.9", fields, false)
    assert_equal "203.0.113.42", proxy.client_address("198.51.100.9", fields, true)
  end

  def test_mtls_proxy_trust_threaded_http2_and_http1
    pems = certificates
    proxy = Tana::Server::Proxy.new(Tana::Server::Proxy::FORWARDED, [], tls: true)
    ctx = Tana::Server::TLS.context(pems[:chain], pems[:key], client_ca: client_pems[:trusted_ca_pem])
    _, port = start_server(ctx, proxy: proxy, http1: true)

    ssl = connect_mtls(port, cert: client_pems[:proxy_a][:cert], key: client_pems[:proxy_a][:key])
    one = Tana::Client.new(ssl, timeout: 5.0)
    one.start
    resp = one.request("GET", "/h2", [["forwarded", "for=203.0.113.7"]])
    assert_equal "scheme=https address=203.0.113.7", resp.body

    ssl1 = connect_mtls(port, cert: client_pems[:proxy_a][:cert], key: client_pems[:proxy_a][:key], alpn: ["http/1.1"])
    ssl1.write("GET /h1 HTTP/1.1\r\nHost: localhost\r\nForwarded: for=203.0.113.8\r\nConnection: close\r\n\r\n")
    raw = ssl1.read
    assert_includes raw, "scheme=https address=203.0.113.8"
  end

  def test_one_way_tls_does_not_grant_tls_proxy_trust
    pems = certificates
    proxy = Tana::Server::Proxy.new(Tana::Server::Proxy::FORWARDED, [], tls: true)
    ctx = Tana::Server::TLS.context(pems[:chain], pems[:key])
    _, port = start_server(ctx, proxy: proxy)

    ssl = connect_mtls(port)
    one = Tana::Client.new(ssl, timeout: 5.0)
    one.start
    resp = one.request("GET", "/untrusted", [["forwarded", "for=203.0.113.7"]])
    assert_equal "scheme=https address=127.0.0.1", resp.body
  end

  def test_mtls_and_proxy_trust_in_reactor_mode
    pems = certificates
    proxy = Tana::Server::Proxy.new(Tana::Server::Proxy::X_FORWARDED_FOR, [], tls: true)
    ctx = Tana::Server::TLS.context(
      pems[:chain],
      pems[:key],
      client_ca: client_pems[:trusted_ca_pem],
      client_cert: client_pems[:proxy_a][:pem],
    )
    server, port = start_server(ctx, proxy: proxy, reactor: true)

    ssl = connect_mtls(port, cert: client_pems[:proxy_a][:cert], key: client_pems[:proxy_a][:key])
    one = Tana::Client.new(ssl, timeout: 5.0)
    one.start
    resp = one.request("GET", "/reactor-h2", [["x-forwarded-for", "198.51.100.55"]])
    assert_equal "scheme=https address=198.51.100.55", resp.body

    ssl1 = connect_mtls(port, cert: client_pems[:proxy_a][:cert], key: client_pems[:proxy_a][:key], alpn: ["http/1.1"])
    ssl1.write("GET /reactor-h1 HTTP/1.1\r\nHost: localhost\r\nX-Forwarded-For: 198.51.100.56\r\nConnection: close\r\n\r\n")
    raw = ssl1.read
    assert_includes raw, "scheme=https address=198.51.100.56"

    assert_handshake_rejected(server, port, cert: client_pems[:proxy_b][:cert], key: client_pems[:proxy_b][:key])
    assert_handshake_rejected(server, port)
  end

  def test_cli_proxy_and_mtls_validation
    proxy = Tana::CLI::Command.proxy({ "--trust-proxy" => "tls", "--proxy-header" => "x-forwarded-for" })
    assert_instance_of Tana::Server::Proxy, proxy
    assert proxy.tls?

    # --tls-client-ca without --tls-cert/--tls-key is rejected
    err_out = StringIO.new
    old_err = $stderr
    $stderr = err_out
    begin
      code = Tana::CLI::Command.serve("app.rb", { "--port" => "0", "--tls-client-ca" => "ca.pem" }, "tana")
      assert_equal 2, code

      code = Tana::CLI::Command.serve("app.rb", { "--port" => "0", "--tls-client-cert" => "client.pem" }, "tana")
      assert_equal 2, code

      code = Tana::CLI::Command.serve("app.rb", { "--port" => "0", "--trust-proxy" => "tls" }, "tana")
      assert_equal 2, code
    ensure
      $stderr = old_err
    end
  end

  def test_pinned_contexts_are_not_kept
    pems = certificates
    before = Tana::Server::TLS::PINNED_CONTEXTS.length
    context = Tana::Server::TLS.context(pems[:chain], pems[:key], client_cert: client_pems[:self_a][:pem])
    assert_equal 1, Tana::Server::TLS.pins(context).length
    assert_equal before, Tana::Server::TLS::PINNED_CONTEXTS.length
  end

  [false, true].each do |reactor|
    define_method("test_proxy_header_and_client_hello_share_deadline_#{reactor ? "reactor" : "threaded"}") do
      context = Tana::Server::TLS.context(certificates[:chain], certificates[:key])
      proxy = Tana::Server::Proxy.new(Tana::Server::Proxy::FORWARDED, ["127.0.0.1"])
      server, port = start_server(context, proxy: proxy, reactor: reactor, proxy_protocol: true)
      socket = TCPSocket.new("127.0.0.1", port)
      @sockets << socket
      header = Tana::Server::ProxyV2::SIGNATURE + [0x20, 0, 0].pack("CCn")
      socket.write(header.byteslice(0, 15))
      timeout = server.config.preface_timeout
      sleep(timeout * 0.5)
      socket.write(header.byteslice(15, 1))
      assert socket.wait_readable(timeout * 0.8), "waiting for ClientHello restarted the handshake timeout"
      assert_nil socket.read(1)
      assert_equal 1, server.counters.event("timeout.handshake")
    end
  end

  def test_silent_clients_leave_before_the_handshake_limit
    pems = certificates
    context = -> { Tana::Server::TLS.context(pems[:chain], pems[:key]) }
    ports = [false, true].map { |reactor| start_server(context.call, reactor: reactor).last }
    @servers.each { |server| server.config.preface_timeout = 10.0 }
    ports.each { |port| @sockets << TCPSocket.new("127.0.0.1", port) }
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    @sockets.each { |socket| assert_nil socket.read(1) }
    assert_in_delta 3.0, Process.clock_gettime(Process::CLOCK_MONOTONIC) - started, 1.0
    @servers.each { |server| assert_equal 1, server.counters.event("timeout.handshake") }
  end

  def test_proxy_protocol_local_connection_does_not_trust_forwarding_headers
    seen = Queue.new
    app = lambda do |request, response|
      seen << request.remote_address
      response.deliver("ok")
    end
    config = Tana::Server::Config.new
    config.error_handler = ->(_, _) {}
    config.goaway_delay = 0.0
    config.proxy = Tana::Server::Proxy.new(Tana::Server::Proxy::X_FORWARDED_FOR, ["127.0.0.1"])
    server = Tana::Server.new(app, config)
    Tana::Server::HTTP1.enable(server)
    ctx = Tana::Server::TLS.context(certificates[:chain], certificates[:key])
    port = Tana::Server::TLS.listen(server, "127.0.0.1", 0, ctx, proxy_protocol: true)
    server.start
    @servers << server

    raw = TCPSocket.new("127.0.0.1", port)
    @sockets << raw
    raw.write(Tana::Server::ProxyV2::SIGNATURE + [0x20, 0x00, 0].pack("CCn"))
    cctx = OpenSSL::SSL::SSLContext.new
    cctx.min_version = OpenSSL::SSL::TLS1_3_VERSION
    cctx.verify_mode = OpenSSL::SSL::VERIFY_NONE
    cctx.alpn_protocols = ["http/1.1"]
    ssl = OpenSSL::SSL::SSLSocket.new(raw, cctx)
    ssl.sync_close = true
    ssl.connect
    @sockets << ssl
    ssl.write("GET / HTTP/1.1\r\nHost: x\r\nX-Forwarded-For: 203.0.113.99\r\nConnection: close\r\n\r\n")
    ssl.read
    refute_equal "203.0.113.99", seen.pop(timeout: 2)
  end
end
