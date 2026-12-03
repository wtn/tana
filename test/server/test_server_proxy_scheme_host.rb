require "test_helper"
require "socket"
require "tana/client"
require "tana/rack"
require "tana/server"
require "tana/server/http1"
require "tana/server/proxy"
require "tana/server/reactor"
require "tana/testing/transport"

class TestServerProxySchemeHost < Minitest::Test
  include TanaTest

  Proxy = Tana::Server::Proxy

  def fields(*pairs)
    block = Tana::HTTP2::HPACK::Block.new
    pairs.each { |name, value| block.add_strings(name, value) }
    Tana::Fields.new(block)
  end

  def test_forwarded_scheme_and_host_from_trusted_peer
    proxy = Proxy.new(Proxy::FORWARDED, ["10.0.0.1"], scheme: true, host: true)
    f = fields(["forwarded", "for=203.0.113.9;proto=https;host=\"app.example.com:8443\""])

    assert_equal "https", proxy.forwarded_scheme("10.0.0.1", f, "http")
    assert_equal "app.example.com:8443", proxy.forwarded_host("10.0.0.1", f)

    # Untrusted peer cannot spoof proto or host.
    assert_equal "http", proxy.forwarded_scheme("198.51.100.7", f, "http")
    assert_nil proxy.forwarded_host("198.51.100.7", f)
  end

  def test_forwarded_chain_uses_edge_trusted_hop_ignoring_client_spoof
    proxy = Proxy.new(Proxy::FORWARDED, ["10.0.0.0/8"], scheme: true, host: true)
    f = fields(["forwarded", "for=1.2.3.4;proto=https;host=spoof.test, for=203.0.113.9;proto=http;host=real.test, for=10.0.0.2;proto=http"])

    assert_equal "203.0.113.9", proxy.client_address("10.0.0.1", f)
    assert_equal "http", proxy.forwarded_scheme("10.0.0.1", f, "http")
    assert_equal "real.test", proxy.forwarded_host("10.0.0.1", f)
  end

  def test_x_forwarded_proto_and_host_from_trusted_peer
    proxy = Proxy.new(Proxy::X_FORWARDED_FOR, ["127.0.0.1"], scheme: true, host: true)
    f = fields(
      ["x-forwarded-for", "203.0.113.10"],
      ["x-forwarded-proto", "http, HTTPS"],
      ["x-forwarded-host", "spoof.test, public.example.com:443"],
    )

    assert_equal "https", proxy.forwarded_scheme("127.0.0.1", f, "http")
    assert_equal "public.example.com:443", proxy.forwarded_host("127.0.0.1", f)

    # Untrusted peer is ignored.
    assert_equal "http", proxy.forwarded_scheme("198.51.100.1", f, "http")
    assert_nil proxy.forwarded_host("198.51.100.1", f)
  end

  def test_x_forwarded_proto_rejects_invalid_scheme_from_trusted_peer
    proxy = Proxy.new(Proxy::X_FORWARDED_FOR, ["127.0.0.1"], scheme: true, host: true)
    f = fields(["x-forwarded-proto", "javascript"])

    err = assert_raises(Tana::Error) { proxy.forwarded_scheme("127.0.0.1", f, "http") }
    assert_equal "FORWARDED-PROTO", err.rule
  end

  def test_forwarded_host_must_be_an_authority
    proxy = Proxy.new(Proxy::X_FORWARDED_FOR, ["127.0.0.1"], host: true)
    %w[bad?host bad#host bad:99999].each do |host|
      assert_rule("FORWARDED-HOST") { proxy.forwarded_host("127.0.0.1", fields(["x-forwarded-host", host])) }
    end
  end

  def test_cleartext_http1_and_reactor_propagate_trusted_scheme_and_host_to_rack
    rack_app = lambda do |env|
      body = "#{env["rack.url_scheme"]}|#{env["HTTP_HOST"]}|#{env["SERVER_NAME"]}|#{env["SERVER_PORT"]}|#{env["REMOTE_ADDR"]}"
      [200, { "content-type" => "text/plain" }, [body]]
    end
    adapter = Tana::Rack::Adapter.new(rack_app)

    [false, true].each do |use_reactor|
      config = Tana::Server::Config.new
      config.proxy = Proxy.new(Proxy::X_FORWARDED_FOR, ["127.0.0.1"], scheme: true, host: true)
      server =
        if use_reactor
          Tana::Server::Reactor.new(adapter, config)
        else
          s = Tana::Server.new(adapter, config)
          Tana::Server::HTTP1.enable(s)
          s
        end
      port = server.listen_tcp("127.0.0.1", 0)
      server.start
      begin
        sock = TCPSocket.new("127.0.0.1", port)
        sock.write(
          "GET / HTTP/1.1\r\n" \
          "Host: internal:9292\r\n" \
          "X-Forwarded-For: 203.0.113.55\r\n" \
          "X-Forwarded-Proto: https\r\n" \
          "X-Forwarded-Host: shop.example.com:443\r\n" \
          "Connection: close\r\n\r\n",
        )
        raw = sock.read
        sock.close
        assert_includes raw, "https|shop.example.com:443|shop.example.com|443|203.0.113.55"
      ensure
        server.stop(1.0)
      end
    end
  end

  def test_forwarded_parameter_host_enforces_authority_validation
    proxy = Proxy.new(Proxy::FORWARDED, ["127.0.0.1"], host: true)
    f = fields([":method", "GET"], [":scheme", "http"], [":authority", "example.com"], [":path", "/"],
               ["forwarded", 'for=198.51.100.1;host="evil.com%00.example.com:99999"'])
    req = Tana::Request.new(f, Tana::Body.new(Tana::Testing::Transport.new, 0))
    assert_rule("FORWARDED-HOST") { proxy.apply(req, "127.0.0.1", f, "http") }
  end

  def test_multi_hop_x_forwarded_proto_and_host_match_trusted_edge_hop
    proxy = Proxy.new(Proxy::X_FORWARDED_FOR, ["127.0.0.1", "10.0.0.1"], scheme: true, host: true)
    f = fields(
      [":method", "GET"],
      [":scheme", "http"],
      [":authority", "x"],
      [":path", "/"],
      ["x-forwarded-for", "198.51.100.7, 10.0.0.1"],
      ["x-forwarded-proto", "https, http"],
      ["x-forwarded-host", "public.example.com, internal.local"],
    )
    req = Tana::Request.new(f, Tana::Body.new(Tana::Testing::Transport.new, 0))
    proxy.apply(req, "127.0.0.1", f, "http")

    assert_equal "198.51.100.7", req.remote_address
    assert_equal "https", req.hop_scheme, "X-Forwarded-Proto picked innermost hop instead of outermost trusted edge"
    assert_equal "public.example.com", req.forwarded_host, "X-Forwarded-Host picked innermost hop instead of outermost trusted edge"
  end

  def test_x_forwarded_host_rejects_trailing_empty_comma_element
    proxy = Proxy.new(Proxy::X_FORWARDED_FOR, ["127.0.0.1"], host: true)
    f = fields([":method", "GET"], [":scheme", "http"], [":authority", "x"], [":path", "/"], ["x-forwarded-host", "evil.com, "])
    req = Tana::Request.new(f, Tana::Body.new(Tana::Testing::Transport.new, 0))
    assert_rule("FORWARDED-HOST") { proxy.apply(req, "127.0.0.1", f, "http") }
  end
end
