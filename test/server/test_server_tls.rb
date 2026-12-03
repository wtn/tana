require "test_helper"
require "support/tls_helper"
require "socket"
require "tana/client"
require "tana/server"
require "tana/server/tls"

# The TLS listener (lib/tana/server/tls.rb) with clients made from the
# openssl gem. The certificate is made in the test.
class TestServerTLS < Minitest::Test
  include TanaTest
  include TLSTest

  class App
    def call(request, response)
      case request.path
      when "/big" then response.deliver("x" * 300_000)
      when "/echo"
        body = "".b
        while (chunk = request.body.read)
          body << chunk
        end
        response.deliver(body)
      when "/ws"
        socket = response.accept_websocket(request)
        socket.write("scheme=#{request.hop_scheme} :scheme=#{request.scheme} address=#{request.remote_address}")
        while (message = socket.read)
          socket.write("echo #{message}")
        end
      else response.deliver("scheme=#{request.hop_scheme} path=#{request.path} address=#{request.remote_address}")
      end
    end
  end

  def setup
    @errors = Queue.new
    config = Tana::Server::Config.new
    errors = @errors
    config.error_handler = ->(error, context) { errors << "#{context}: #{error.message}" }
    config.preface_timeout = 1.0
    @server = Tana::Server.new(App.new, config)
    yield @server if block_given?
    pems = certificates
    @context = Tana::Server::TLS.context(pems[:chain], pems[:key])
    @port = Tana::Server::TLS.listen(@server, "127.0.0.1", 0, @context)
    @server.start
    @sockets = []
  end

  def teardown
    @sockets.each do |socket|
      socket.close
    rescue IOError, OpenSSL::SSL::SSLError
      nil
    end
    @server.stop(1.0)
  end

  # A TLS socket to the listener that verifies the certificate.
  def connect(alpn: ["h2"], max_version: nil)
    context = OpenSSL::SSL::SSLContext.new
    context.verify_mode = OpenSSL::SSL::VERIFY_PEER
    store = OpenSSL::X509::Store.new
    store.add_cert(certificates[:ca])
    context.cert_store = store
    context.alpn_protocols = alpn if alpn
    context.max_version = max_version if max_version
    raw = TCPSocket.new("127.0.0.1", @port)
    raw.timeout = 5.0
    ssl = OpenSSL::SSL::SSLSocket.new(raw, context)
    ssl.hostname = "localhost"
    ssl.sync_close = true
    @sockets << ssl
    ssl.connect
    ssl
  end

  def client(**options)
    one = Tana::Client.new(connect(**options), timeout: 5.0)
    one.start
    one
  end

  def test_request_with_alpn_h2
    ssl = connect

    assert_equal "h2", ssl.alpn_protocol
    assert_equal "TLSv1.3", ssl.ssl_version
    assert_equal ["/CN=localhost", "/CN=Tana Test CA"], ssl.peer_cert_chain.map { |one| one.subject.to_s }
    one = Tana::Client.new(ssl, timeout: 5.0)
    one.start
    response = one.request("GET", "/a")

    assert_equal 200, response.status
    assert_equal "scheme=https path=/a address=127.0.0.1", response.body
    assert_equal 1, @server.counters.connections_total
  end

  # More bytes than one TLS record and than the send windows.
  def test_large_response_and_request_body
    one = client

    assert_equal 300_000, one.request("GET", "/big").body.bytesize
    body = "y" * 200_000

    echoed = one.request("POST", "/echo", [["content-length", body.bytesize.to_s]], body).body

    assert_equal body.bytesize, echoed.bytesize
    assert_equal binary(body), echoed
  end

  def test_concurrent_connections
    bodies = Array.new(8) do |i|
      Thread.new do
        one = client
        Array.new(5) { |j| one.request("GET", "/c#{i}-#{j}").body }
      end
    end.map(&:value)

    assert_equal Array.new(8) { |i| Array.new(5) { |j| "scheme=https path=/c#{i}-#{j} address=127.0.0.1" } }, bodies
  end

  # RFC 7301 3.2: an offer with no h2 and no http/1.1 ends the
  # handshake.
  def test_alpn_offer_without_h2_and_http1_fails_the_handshake
    assert_raises(OpenSSL::SSL::SSLError) { connect(alpn: ["spdy/3.1"]).read(1) }
    sleep 0.05 until @server.counters.event("tls.handshake_failed") == 1

    assert_equal 0, @server.counters.connections_total
  end

  # A client with no ALPN extension is taken as prior knowledge.
  def test_client_with_no_alpn_extension
    ssl = connect(alpn: nil)

    assert_nil ssl.alpn_protocol
    one = Tana::Client.new(ssl, timeout: 5.0)
    one.start

    assert_equal "scheme=https path=/b address=127.0.0.1", one.request("GET", "/b").body
  end

  def test_tls_1_2_is_refused
    assert_raises(OpenSSL::SSL::SSLError) { connect(max_version: OpenSSL::SSL::TLS1_2_VERSION) }
  end

  # A client that opens the TCP connection and sends nothing: the
  # handshake ends at preface_timeout and the accept loop goes on.
  def test_handshake_timeout
    idle = TCPSocket.new("127.0.0.1", @port)

    assert_equal "scheme=https path=/a address=127.0.0.1", client.request("GET", "/a").body
    assert_nil idle.read(1)
    assert_equal 1, @server.counters.event("timeout.handshake")
  ensure
    idle&.close
  end

  def test_bytes_that_are_not_tls
    raw = TCPSocket.new("127.0.0.1", @port)
    raw.write("PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n")
    begin
      raw.read
    rescue Errno::ECONNRESET
      nil
    end
    sleep 0.05 until @server.counters.event("tls.handshake_failed") == 1

    assert_equal 0, @server.counters.connections_total
  ensure
    raw&.close
  end

  # The TLS listener on ::1, with the certificate checked for the
  # address.
  def test_ipv6_listener
    begin
      port = Tana::Server::TLS.listen(@server, "::1", 0, @context)
    rescue SystemCallError, SocketError
      skip "the machine has no IPv6 loopback address"
    end
    @server.start
    context = OpenSSL::SSL::SSLContext.new
    context.verify_mode = OpenSSL::SSL::VERIFY_PEER
    store = OpenSSL::X509::Store.new
    store.add_cert(certificates[:ca])
    context.cert_store = store
    context.verify_hostname = true
    context.alpn_protocols = ["h2"]
    ssl = OpenSSL::SSL::SSLSocket.new(TCPSocket.new("::1", port), context)
    ssl.hostname = "localhost"
    ssl.sync_close = true
    @sockets << ssl
    ssl.connect
    ssl.post_connection_check("::1")
    one = Tana::Client.new(ssl, timeout: 5.0)
    one.start

    assert_equal "scheme=https path=/a address=::1", one.request("GET", "/a").body
  end

  # Reads an HTTP/1.1 response head from the TLS socket: the status
  # line, the fields and the bytes after the head.
  def http1_response(ssl)
    head = "".b
    head << ssl.readpartial(4096) until head.include?("\r\n\r\n")
    head, rest = head.split("\r\n\r\n", 2)
    fields = head.lines.drop(1).to_h { |line| line.strip.split(": ", 2).then { |name, value| [name.downcase, value] } }
    [head.lines.first.strip, fields, rest.to_s]
  end

  # An HTTP/1.1 client on the TLS listener, as on a cleartext
  # listener: ALPN selects http/1.1, and a plain request gets the
  # 426 that says the server speaks HTTP/2.
  def test_http1_request_over_tls_gets_a_426
    ["http/1.1", nil].each do |protocol|
      ssl = connect(alpn: protocol ? [protocol] : nil)

      protocol.nil? ? assert_nil(ssl.alpn_protocol) : assert_equal(protocol, ssl.alpn_protocol)
      ssl.write("GET / HTTP/1.1\r\nHost: localhost\r\n\r\n")
      status, fields, rest = http1_response(ssl)
      body = rest + ssl.read.to_s

      assert_equal ["HTTP/1.1 426 Upgrade Required", "HTTP/2.0"], [status, fields["upgrade"]]
      assert_includes body, "This server (Tana) speaks HTTP/2, and the request came as HTTP/1.x."
    end
    assert_equal 2, @server.counters.event("refused.http1")
  end

  # A WebSocket upgrade over HTTP/1.1 on the TLS listener.
  def test_websocket_upgrade_over_tls
    require "tana/server/upgrade"
    require "tana/websocket"
    require "tana/websocket/decoder"
    @server.stop(1.0)
    setup { |server| Tana::Server::Upgrade.enable(server) }
    ssl = connect(alpn: ["http/1.1"])
    ssl.write("GET /ws HTTP/1.1\r\nHost: localhost\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n" \
              "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n\r\n")
    status, fields, rest = http1_response(ssl)

    assert_equal ["HTTP/1.1 101 Switching Protocols", "s3pPLMBiTxaQ9kYGzzhZRbK+xOo="], [status, fields["sec-websocket-accept"]]
    decoder = Tana::WebSocket::Decoder.new(1_048_576, false)
    decoder.feed(rest)
    events = []
    message = "m" * 100_000
    ssl.write(Tana::WebSocket.append_masked("".b, Tana::WebSocket::TEXT, message, true, "\x37\xfa\x21\x3d".b))
    while events.length < 2
      if decoder.next_event == Tana::WebSocket::Decoder::TEXT_MESSAGE
        events << decoder.payload
      else
        decoder.feed(ssl.readpartial(65_536))
      end
    end

    assert_equal ["scheme=https :scheme=https address=127.0.0.1", "echo #{message}"], events
    # HTTP/2 on the same listener.
    assert_equal "scheme=https path=/a address=127.0.0.1", client.request("GET", "/a").body
  end

  def test_certificate_text
    assert_rule("TLS-CERTIFICATE") { Tana::Server::TLS.context("", certificates[:key]) }
    assert_rule("TLS-CERTIFICATE") { Tana::Server::TLS.context("-----BEGIN CERTIFICATE-----\nAAAA\n", certificates[:key]) }
  end

  # The close of the client ends the session with no error report.
  def test_client_close
    one = client
    one.request("GET", "/a")
    one.close
    sleep 0.05 until @server.connection_count == 0

    assert_predicate @errors, :empty?
  end

  def proxy_v2_ipv4_header(src_bytes, dst_bytes = [127, 0, 0, 1], sport: 54_321, dport: 443, tlv: "".b)
    payload = src_bytes.pack("C4") + dst_bytes.pack("C4") + [sport, dport].pack("nn") + tlv
    Tana::Server::ProxyV2::SIGNATURE + [0x21, 0x11, payload.bytesize].pack("CCn") + payload
  end

  def proxy_v2_ipv6_header(src_bytes, dst_bytes = ("\x00".b * 15) + "\x01".b, sport: 54_321, dport: 443, tlv: "".b)
    payload = src_bytes + dst_bytes + [sport, dport].pack("nn") + tlv
    Tana::Server::ProxyV2::SIGNATURE + [0x21, 0x21, payload.bytesize].pack("CCn") + payload
  end

  def connect_with_prefix(port, prefix)
    context = OpenSSL::SSL::SSLContext.new
    context.verify_mode = OpenSSL::SSL::VERIFY_NONE
    context.alpn_protocols = ["h2"]
    raw = TCPSocket.new("127.0.0.1", port)
    raw.write(prefix)
    ssl = OpenSSL::SSL::SSLSocket.new(raw, context)
    ssl.sync_close = true
    @sockets << ssl
    ssl.connect
    one = Tana::Client.new(ssl, timeout: 5.0)
    one.start
    one
  end

  def test_proxy_protocol_v2_ipv4_ipv6_local_and_invalid
    @server.config.proxy = Tana::Server::Proxy.new(Tana::Server::Proxy::FORWARDED, ["127.0.0.1"])
    pp_port = Tana::Server::TLS.listen(@server, "127.0.0.1", 0, @context, proxy_protocol: true)
    @server.start

    # IPv4 source address with a trailing TLV.
    tlv = "\x01\x00\x03foo".b
    one = connect_with_prefix(pp_port, proxy_v2_ipv4_header([203, 0, 113, 42], tlv: tlv))
    assert_equal "scheme=https path=/v4 address=203.0.113.42", one.request("GET", "/v4").body

    # IPv6 source address (2001:db8::7).
    ipv6 = [0x2001, 0x0db8, 0, 0, 0, 0, 0, 7].pack("n8")
    two = connect_with_prefix(pp_port, proxy_v2_ipv6_header(ipv6))
    assert_equal "scheme=https path=/v6 address=2001:db8::7", two.request("GET", "/v6").body

    # IPv4-mapped IPv6 source address (::ffff:192.0.2.9) collapses to IPv4.
    mapped = [0, 0, 0, 0, 0, 0xffff, 0xc000, 0x0209].pack("n8")
    mapped_client = connect_with_prefix(pp_port, proxy_v2_ipv6_header(mapped))
    assert_equal "scheme=https path=/mapped address=192.0.2.9", mapped_client.request("GET", "/mapped").body

    # LOCAL command keeps the real TCP peer address.
    local_hdr = Tana::Server::ProxyV2::SIGNATURE + [0x20, 0x00, 0].pack("CCn")
    three = connect_with_prefix(pp_port, local_hdr)
    assert_equal "scheme=https path=/local address=127.0.0.1", three.request("GET", "/local").body

    # Malformed header closes cleanly and counts tls.proxy_v2_failed.
    bad = TCPSocket.new("127.0.0.1", pp_port)
    @sockets << bad
    bad.write("not a proxy header at all")
    begin
      bad.read
    rescue Errno::ECONNRESET
      nil
    end
    sleep 0.05 until @server.counters.event("tls.proxy_v2_failed") == 1
    assert_equal 1, @server.counters.event("tls.proxy_v2_failed")

    # Silent client before PROXY v2 header times out and counts timeout.handshake.
    @server.config.preface_timeout = 0.05
    silent = TCPSocket.new("127.0.0.1", pp_port)
    @sockets << silent
    sleep 0.02 until @server.counters.event("timeout.handshake") == 1
    assert_equal 1, @server.counters.event("timeout.handshake")
  end

  def test_tana_health_over_tls
    require "rbconfig"
    require "tmpdir"
    require "tana/cli/health"
    @server.config.health_path = "/up"

    Dir.mktmpdir("tana-tls-health") do |dir|
      ca_file = File.join(dir, "ca.pem")
      File.write(ca_file, certificates[:ca].to_pem)
      root = File.expand_path("../..", __dir__)
      tana = [RbConfig.ruby, "-I", File.join(root, "lib"), File.join(root, "exe/tana")]

      assert Tana::CLI::Health.check(nil, "127.0.0.1", @port, "/up", 2.0, tls: true, tls_ca: ca_file, tls_sni: "localhost")
      assert Tana::CLI::Health.check(nil, "127.0.0.1", @port, "/up", 2.0, tls: true, tls_insecure: true)
      refute Tana::CLI::Health.check(nil, "127.0.0.1", @port, "/up", 2.0, tls: true)
      assert system(*tana, "health", "--port", @port.to_s, "--tls", "--tls-ca", ca_file, "--tls-sni", "localhost")
      assert system(*tana, "health", "--port", @port.to_s, "--tls", "--tls-insecure")
      refute system(*tana, "health", "--port", @port.to_s, "--tls", err: File::NULL)
    end
  end

  def test_tls_write_timeout_ends_stalled_connection
    @server.stop(1.0)
    app = lambda do |_request, response|
      response["content-type"] = "application/octet-stream"
      response.deliver("t" * 4_000_000)
    end
    config = Tana::Server::Config.new
    config.send_buffer_size = 8_192
    config.write_timeout = 0.15
    config.error_handler = lambda { |error, context| @errors << "#{context}: #{error.message}" }
    @server = Tana::Server.new(app, config)
    @port = Tana::Server::TLS.listen(@server, "127.0.0.1", 0, @context)
    @server.start

    ssl = connect
    one = Tana::Client.new(ssl, timeout: 5.0)
    one.start(16 * 1024 * 1024)
    one.send_headers(1, [[":method", "GET"], [":scheme", "https"], [":authority", "localhost"], [":path", "/stall"]], true)

    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 2.0
    sleep(0.01) until @server.connection_count == 0 || Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
    assert_equal 0, @server.connection_count
    assert_operator @server.counters.event("timeout.write"), :>=, 1
  end

  def test_tls_socket_write_times_out_when_peer_stalls
    server_tcp = TCPServer.new("127.0.0.1", 0)
    port = server_tcp.local_address.ip_port
    server_raw = nil
    accepted = Thread.new do
      server_raw = server_tcp.accept
      server_raw.setsockopt(Socket::SOL_SOCKET, Socket::SO_SNDBUF, 8_192)
      ssl = OpenSSL::SSL::SSLSocket.new(server_raw, @context)
      ssl.accept
      Tana::Server::TLS::Socket.new(ssl, server_raw, 0.1)
    end
    client_ctx = OpenSSL::SSL::SSLContext.new
    client_ctx.verify_mode = OpenSSL::SSL::VERIFY_NONE
    client_ctx.alpn_protocols = ["h2"]
    client_raw = TCPSocket.new("127.0.0.1", port)
    client_ssl = OpenSSL::SSL::SSLSocket.new(client_raw, client_ctx)
    client_ssl.sync_close = true
    client_ssl.connect
    tls_socket = accepted.value

    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    assert_raises(IOError) { tls_socket.write("x" * 4_000_000) }
    elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
    assert_operator elapsed, :<, 2.0
  ensure
    tls_socket&.close
    client_ssl&.close
    server_tcp&.close
  end
end
