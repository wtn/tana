require "test_helper"
require "support/tls_helper"
require "socket"
require "tana/client"
require "tana/server"
require "tana/server/http1"
require "tana/server/lifecycle"
require "tana/server/reactor"
require "tana/server/tls"

class TestServerTLSReloadSNI < Minitest::Test
  include TanaTest
  include TLSTest

  class App
    def call(request, response)
      response.deliver("ok:#{request.path}")
    end
  end

  def make_cert_pair(cn, san)
    ca_key = OpenSSL::PKey::EC.generate("prime256v1")
    ca = TLSTest.certificate("/CN=#{cn} CA", ca_key, nil, nil, true)
    key = OpenSSL::PKey::EC.generate("prime256v1")
    leaf = OpenSSL::X509::Certificate.new
    leaf.version = 2
    leaf.serial = 2
    leaf.subject = OpenSSL::X509::Name.parse("/CN=#{cn}")
    leaf.issuer = ca.subject
    leaf.public_key = key
    leaf.not_before = Time.now - 60
    leaf.not_after = Time.now + 3600
    ext = OpenSSL::X509::ExtensionFactory.new
    ext.subject_certificate = leaf
    ext.issuer_certificate = ca
    leaf.add_extension(ext.create_extension("basicConstraints", "CA:FALSE", true))
    leaf.add_extension(ext.create_extension("subjectAltName", san))
    leaf.sign(ca_key, "SHA256")
    { ca: ca, chain: leaf.to_pem + ca.to_pem, key: key.to_pem }
  end

  def setup
    @servers = []
    @sockets = []
  end

  def teardown
    @sockets.each do |s|
      s.close
    rescue IOError, OpenSSL::SSL::SSLError
      nil
    end
    @servers.each { |s| s.stop(1.0) }
  end

  def connect(port, ca:, hostname: "localhost")
    ctx = OpenSSL::SSL::SSLContext.new
    ctx.verify_mode = OpenSSL::SSL::VERIFY_PEER
    store = OpenSSL::X509::Store.new
    store.add_cert(ca)
    ctx.cert_store = store
    ctx.alpn_protocols = ["h2"]
    raw = TCPSocket.new("127.0.0.1", port)
    raw.timeout = 5.0
    ssl = OpenSSL::SSL::SSLSocket.new(raw, ctx)
    ssl.hostname = hostname
    ssl.sync_close = true
    @sockets << ssl
    ssl.connect
    ssl
  end

  def test_hot_tls_reload_threaded_keeps_existing_connection_and_serves_new_cert
    p1 = make_cert_pair("first.test", "DNS:first.test,IP:127.0.0.1")
    p2 = make_cert_pair("second.test", "DNS:second.test,IP:127.0.0.1")

    seen = Queue.new
    resume = Queue.new
    server = Tana::Server.new(lambda do |request, response|
      if request.path == "/held"
        response.write("before")
        seen << true
        resume.pop
        response.write("after")
      else
        response.deliver("ok:#{request.path}")
      end
    end)
    port = Tana::Server::TLS.listen(server, "127.0.0.1", 0, Tana::Server::TLS.context(p1[:chain], p1[:key]))
    server.start
    @servers << server

    ssl1 = connect(port, ca: p1[:ca], hostname: "first.test")
    assert_equal "/CN=first.test", ssl1.peer_cert.subject.to_s
    client1 = Tana::Client.new(ssl1, timeout: 5.0)
    client1.start
    assert_equal "ok:/before", client1.request("GET", "/before").body

    [3, 5].each do |id|
      client1.send_headers(id, [[":method", "GET"], [":scheme", "https"], [":authority", "first.test"], [":path", "/held"]], true)
    end
    2.times { assert seen.pop(timeout: 5) }
    server.reload_tls(Tana::Server::TLS.context(p2[:chain], p2[:key]))

    # New connection gets the rotated certificate.
    ssl2 = connect(port, ca: p2[:ca], hostname: "second.test")
    assert_equal "/CN=second.test", ssl2.peer_cert.subject.to_s
    client2 = Tana::Client.new(ssl2, timeout: 5.0)
    client2.start
    assert_equal "ok:/after", client2.request("GET", "/after").body
    resume.close
    bodies = { 3 => +"", 5 => +"" }
    finished = []
    frame = Tana::HTTP2::Frame
    until finished.size == 2
      type = client1.read_frame
      assert_operator type, :>=, 0
      client1.handle
      next unless type == frame::DATA

      id = client1.frame_stream_id
      bodies.fetch(id) << client1.frame_payload
      finished << id if client1.frame_flags & frame::FLAG_END_STREAM != 0
    end
    assert_equal [3, 5], finished.sort
    assert_equal ["beforeafter", "beforeafter"], bodies.values
  ensure
    resume&.close
  end

  def test_hot_tls_reload_reactor
    p1 = make_cert_pair("r1.test", "DNS:r1.test,IP:127.0.0.1")
    p2 = make_cert_pair("r2.test", "DNS:r2.test,IP:127.0.0.1")

    server = Tana::Server::Reactor.new(App.new)
    port = server.listen_tls("127.0.0.1", 0, Tana::Server::TLS.context(p1[:chain], p1[:key]))
    server.start
    @servers << server

    ssl1 = connect(port, ca: p1[:ca], hostname: "r1.test")
    assert_equal "/CN=r1.test", ssl1.peer_cert.subject.to_s

    server.reload_tls(Tana::Server::TLS.context(p2[:chain], p2[:key]))

    ssl2 = connect(port, ca: p2[:ca], hostname: "r2.test")
    assert_equal "/CN=r2.test", ssl2.peer_cert.subject.to_s
    client2 = Tana::Client.new(ssl2, timeout: 5.0)
    client2.start
    assert_equal "ok:/reactor-rotated", client2.request("GET", "/reactor-rotated").body
  end

  def test_sni_selects_exact_wildcard_and_default_contexts
    default_p = make_cert_pair("default.test", "DNS:default.test,DNS:other.test")
    api_p = make_cert_pair("api.example.test", "DNS:api.example.test")
    wild_p = make_cert_pair("*.tenant.test", "DNS:*.tenant.test")

    default_ctx = Tana::Server::TLS.context(default_p[:chain], default_p[:key])
    api_ctx = Tana::Server::TLS.context(api_p[:chain], api_p[:key])
    wild_ctx = Tana::Server::TLS.context(wild_p[:chain], wild_p[:key])

    Tana::Server::TLS.sni(default_ctx, {
      "API.Example.Test" => api_ctx,
      "*.tenant.test" => wild_ctx,
    })

    server = Tana::Server.new(App.new)
    port = Tana::Server::TLS.listen(server, "127.0.0.1", 0, default_ctx)
    server.start
    @servers << server

    ssl_api = connect(port, ca: api_p[:ca], hostname: "api.example.test")
    assert_equal "/CN=api.example.test", ssl_api.peer_cert.subject.to_s

    ssl_wild = connect(port, ca: wild_p[:ca], hostname: "acme.tenant.test")
    assert_equal "/CN=*.tenant.test", ssl_wild.peer_cert.subject.to_s

    ssl_def = connect(port, ca: default_p[:ca], hostname: "other.test")
    assert_equal "/CN=default.test", ssl_def.peer_cert.subject.to_s
  end

  def test_lifecycle_reload_triggers_callback_without_stopping
    server = Tana::Server.new(App.new)
    server.listen_tcp("127.0.0.1", 0)
    reloaded = Queue.new
    lifecycle = Tana::Server::Lifecycle.new(server, on_reload: -> { reloaded << :ok })
    thread = Thread.new { lifecycle.run(trap: false) }
    sleep(0.05)

    lifecycle.reload
    assert_equal :ok, reloaded.pop(timeout: 2.0)

    lifecycle.stop
    thread.join(2.0)
  end

  def test_sni_rejects_different_client_authentication
    pair = make_cert_pair("localhost", "DNS:localhost")
    tls = Tana::Server::TLS
    default = tls.context(pair[:chain], pair[:key])
    admin = tls.context(pair[:chain], pair[:key], client_ca: pair[:ca].to_pem)
    assert_rule("TLS-SNI") { tls.sni(default, "admin.test" => admin) }
    pinned = tls.context(pair[:chain], pair[:key], client_cert: pair[:ca].to_pem)
    assert_rule("TLS-SNI") { tls.sni(admin, "*.test" => pinned) }
  end

  def test_tls_reload_revokes_removed_client_pin_on_existing_connection
    key_a = OpenSSL::PKey::EC.generate("prime256v1")
    cert_a = TLSTest.certificate("/CN=client-a", key_a, nil, nil, false)
    key_b = OpenSSL::PKey::EC.generate("prime256v1")
    cert_b = TLSTest.certificate("/CN=client-b", key_b, nil, nil, false)
    ctx_a = Tana::Server::TLS.context(certificates[:chain], certificates[:key], client_cert: cert_a.to_pem)
    ctx_b = Tana::Server::TLS.context(certificates[:chain], certificates[:key], client_cert: cert_b.to_pem)

    config = Tana::Server::Config.new
    config.goaway_delay = 0.0
    server = Tana::Server.new(App.new, config)
    port = Tana::Server::TLS.listen(server, "127.0.0.1", 0, ctx_a)
    server.start
    @servers << server

    raw = TCPSocket.new("127.0.0.1", port)
    @sockets << raw
    cctx = OpenSSL::SSL::SSLContext.new
    cctx.min_version = OpenSSL::SSL::TLS1_3_VERSION
    cctx.verify_mode = OpenSSL::SSL::VERIFY_NONE
    cctx.alpn_protocols = ["h2"]
    cctx.cert = cert_a
    cctx.key = key_a
    ssl = OpenSSL::SSL::SSLSocket.new(raw, cctx)
    ssl.sync_close = true
    ssl.connect
    @sockets << ssl
    client = Tana::Client.new(ssl, timeout: 2.0)
    client.start
    assert_equal 200, client.request("GET", "/before").status

    server.reload_tls(ctx_b)
    rejected =
      begin
        client.request("GET", "/after").status != 200
      rescue StandardError
        true
      end
    assert rejected, "revoked client_a remained authenticated after TLS reload"
  end

  def test_sni_accepts_separate_mtls_contexts_with_same_ca
    c1 = Tana::Server::TLS.context(certificates[:chain], certificates[:key], client_ca: certificates[:chain])
    c2 = Tana::Server::TLS.context(certificates[:chain], certificates[:key], client_ca: certificates[:chain])
    result = Tana::Server::TLS.sni(c1, { "api.example.test" => c2 })
    assert_same c1, result
  end

  def test_sni_isolates_tls13_session_tickets_across_virtual_hosts
    skip "LibreSSL has no TLS 1.3 session tickets" if OpenSSL::OPENSSL_LIBRARY_VERSION.start_with?("LibreSSL")
    key_a = OpenSSL::PKey::EC.generate("prime256v1")
    cert_a = TLSTest.certificate("/CN=default.example.test", key_a, nil, nil, false)
    key_b = OpenSSL::PKey::EC.generate("prime256v1")
    cert_b = TLSTest.certificate("/CN=api.example.test", key_b, nil, nil, false)
    sni_default = Tana::Server::TLS.context(cert_a.to_pem, key_a.to_pem)
    sni_api = Tana::Server::TLS.context(cert_b.to_pem, key_b.to_pem)
    Tana::Server::TLS.sni(sni_default, { "api.example.test" => sni_api })

    server = Tana::Server.new(App.new, Tana::Server::Config.new)
    Tana::Server::HTTP1.enable(server)
    port = Tana::Server::TLS.listen(server, "127.0.0.1", 0, sni_default)
    server.start
    @servers << server

    ticket = nil
    cctx = OpenSSL::SSL::SSLContext.new
    cctx.min_version = OpenSSL::SSL::TLS1_3_VERSION
    cctx.verify_mode = OpenSSL::SSL::VERIFY_NONE
    cctx.alpn_protocols = ["http/1.1"]
    cctx.session_cache_mode = OpenSSL::SSL::SSLContext::SESSION_CACHE_CLIENT
    cctx.session_new_cb = proc { |args| ticket ||= args.last }

    raw1 = TCPSocket.new("127.0.0.1", port)
    @sockets << raw1
    ssl1 = OpenSSL::SSL::SSLSocket.new(raw1, cctx)
    ssl1.sync_close = true
    ssl1.hostname = "default.example.test"
    ssl1.connect
    @sockets << ssl1
    ssl1.write("GET / HTTP/1.1\r\nHost: default.example.test\r\nConnection: close\r\n\r\n")
    ssl1.read if ssl1.wait_readable(0.5)
    assert ticket, "TLS 1.3 server issued no ticket on one-way TLS context"

    raw2 = TCPSocket.new("127.0.0.1", port)
    @sockets << raw2
    ssl2 = OpenSSL::SSL::SSLSocket.new(raw2, cctx)
    ssl2.sync_close = true
    ssl2.hostname = "api.example.test"
    ssl2.session = ticket
    ssl2.connect
    @sockets << ssl2
    refute ssl2.session_reused?, "TLS 1.3 ticket issued for default.example.test resumed on api.example.test"
  end

  def test_sni_aligns_alpn_with_server_protocol
    [Tana::Server, Tana::Server::Reactor].each do |mode|
      key_a = OpenSSL::PKey::EC.generate("prime256v1")
      cert_a = TLSTest.certificate("/CN=default.example.test", key_a, nil, nil, false)
      key_b = OpenSSL::PKey::EC.generate("prime256v1")
      cert_b = TLSTest.certificate("/CN=api.example.test", key_b, nil, nil, false)
      sni_default = Tana::Server::TLS.context(cert_a.to_pem, key_a.to_pem)
      sni_api = Tana::Server::TLS.context(cert_b.to_pem, key_b.to_pem)
      Tana::Server::TLS.sni(sni_default, { "api.example.test" => sni_api })

      config = Tana::Server::Config.new
      config.protocol = :h1
      config.error_handler = ->(_, _) {}
      server = mode.new(App.new, config)
      Tana::Server::HTTP1.enable(server) if mode == Tana::Server
      port = mode == Tana::Server ? Tana::Server::TLS.listen(server, "127.0.0.1", 0, sni_default) : server.listen_tls("127.0.0.1", 0, sni_default)
      server.start
      @servers << server

      cctx = OpenSSL::SSL::SSLContext.new
      cctx.min_version = OpenSSL::SSL::TLS1_3_VERSION
      cctx.verify_mode = OpenSSL::SSL::VERIFY_NONE
      cctx.alpn_protocols = ["h2", "http/1.1"]
      raw = TCPSocket.new("127.0.0.1", port)
      @sockets << raw
      ssl = OpenSSL::SSL::SSLSocket.new(raw, cctx)
      ssl.sync_close = true
      ssl.hostname = "api.example.test"
      ssl.connect
      @sockets << ssl

      assert_equal "http/1.1", ssl.alpn_protocol, "#{mode} SNI host context selected ALPN #{ssl.alpn_protocol.inspect} on protocol=:h1 server"
      ssl.write("GET /sni-h1 HTTP/1.1\r\nHost: api.example.test\r\nConnection: close\r\n\r\n")
      reply = ssl.wait_readable(1.0) ? ssl.read : ""
      assert_includes reply, "HTTP/1.1 200 OK"
      assert_includes reply, "ok:/sni-h1"
    end
  end
end
