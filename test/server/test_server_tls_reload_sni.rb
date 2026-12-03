require "test_helper"
require "support/tls_helper"
require "socket"
require "tana/client"
require "tana/server"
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

    server = Tana::Server.new(App.new)
    port = Tana::Server::TLS.listen(server, "127.0.0.1", 0, Tana::Server::TLS.context(p1[:chain], p1[:key]))
    server.start
    @servers << server

    ssl1 = connect(port, ca: p1[:ca], hostname: "first.test")
    assert_equal "/CN=first.test", ssl1.peer_cert.subject.to_s
    client1 = Tana::Client.new(ssl1, timeout: 5.0)
    client1.start
    assert_equal "ok:/before", client1.request("GET", "/before").body

    server.reload_tls(Tana::Server::TLS.context(p2[:chain], p2[:key]))

    # Existing connection keeps working after reload.
    assert_equal "ok:/still-alive", client1.request("GET", "/still-alive").body

    # New connection gets the rotated certificate.
    ssl2 = connect(port, ca: p2[:ca], hostname: "second.test")
    assert_equal "/CN=second.test", ssl2.peer_cert.subject.to_s
    client2 = Tana::Client.new(ssl2, timeout: 5.0)
    client2.start
    assert_equal "ok:/after", client2.request("GET", "/after").body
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
end
