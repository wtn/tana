require "test_helper"
require "tana/server/proxy"
require "tana/server/proxy_v2"

class TestServerProxy < Minitest::Test
  include TanaTest

  Proxy = Tana::Server::Proxy

  def fields(*pairs)
    block = Tana::HTTP2::HPACK::Block.new
    pairs.each { |name, value| block.add_strings(name, value) }
    Tana::Fields.new(block)
  end

  def test_proxy_protocol_disables_forwarding_for_a_trusted_peer
    proxy = Proxy.new(Proxy::FORWARDED, ["10.0.0.1"], tls: true, scheme: true, host: true)
    headers = fields(["forwarded", "for=203.0.113.9;proto=http;host=other.test"])
    assert proxy.trusted_peer?("10.0.0.1")
    refute proxy.trusted_peer?("10.0.0.1", false, true)
    refute proxy.trusted_peer?("10.0.0.1", true, true)
    assert_equal "10.0.0.1", proxy.client_address("10.0.0.1", headers, false, true)
    assert_equal "https", proxy.forwarded_scheme("10.0.0.1", headers, "https", false, true)
    assert_nil proxy.forwarded_host("10.0.0.1", headers, false, true)
  end

  def test_an_untrusted_peer_keeps_its_own_address
    proxy = Proxy.new(Proxy::FORWARDED, ["10.0.0.1"])
    forged = fields(["forwarded", "for=203.0.113.9"], ["x-forwarded-for", "203.0.113.9"])

    assert_equal "198.51.100.7", proxy.client_address("198.51.100.7", forged)
    assert_nil proxy.client_address(nil, forged)
  end

  def test_a_trusted_peer_without_the_field
    proxy = Proxy.new(Proxy::FORWARDED, ["10.0.0.1"])

    assert_equal "10.0.0.1", proxy.client_address("10.0.0.1", fields(["x-forwarded-for", "203.0.113.9"]))
  end

  def test_forwarded_from_a_trusted_peer
    proxy = Proxy.new(Proxy::FORWARDED, ["10.0.0.1"])

    assert_equal "203.0.113.9", proxy.client_address("10.0.0.1", fields(["forwarded", "proto=http;host=\"example.com:8080\";for=203.0.113.9"]))
    assert_equal "2001:db8::1", proxy.client_address("10.0.0.1", fields(["forwarded", "for=\"[2001:db8::1]:4711\""]))
  end

  # The client wrote the first element, and the proxy appended the second.
  def test_the_rightmost_address_that_is_not_a_trusted_proxy
    proxy = Proxy.new(Proxy::FORWARDED, ["10.0.0.1", "10.0.0.2"])

    assert_equal "203.0.113.9", proxy.client_address("10.0.0.1", fields(["forwarded", "for=192.0.2.66, for=203.0.113.9"]))
    assert_equal "203.0.113.9", proxy.client_address("10.0.0.1", fields(["forwarded", "for=192.0.2.66"], ["forwarded", "for=203.0.113.9, for=10.0.0.2"]))
    assert_equal "10.0.0.2", proxy.client_address("10.0.0.1", fields(["forwarded", "for=10.0.0.2"]))
  end

  def test_an_element_without_an_address
    proxy = Proxy.new(Proxy::FORWARDED, ["10.0.0.1"])

    assert_nil proxy.client_address("10.0.0.1", fields(["forwarded", "for=203.0.113.9, for=unknown"]))
    assert_nil proxy.client_address("10.0.0.1", fields(["forwarded", "for=_hidden"]))
    assert_nil proxy.client_address("10.0.0.1", fields(["forwarded", "proto=https"]))
  end

  def test_x_forwarded_for
    proxy = Proxy.new(Proxy::X_FORWARDED_FOR, ["10.0.0.1", "10.0.0.2"])
    list = fields(["x-forwarded-for", "192.0.2.66, 203.0.113.9"], ["x-forwarded-for", "10.0.0.2"], ["forwarded", "for=198.51.100.1"])

    assert_equal "203.0.113.9", proxy.client_address("10.0.0.1", list)
    assert_equal "198.51.100.7", proxy.client_address("198.51.100.7", list)
  end

  def test_a_unix_socket_peer
    list = fields(["forwarded", "for=203.0.113.9"])

    assert_equal "203.0.113.9", Proxy.new(Proxy::FORWARDED, [], unix: true).client_address(nil, list)
    assert_nil Proxy.new(Proxy::FORWARDED, []).client_address(nil, list)
  end

  def test_a_malformed_field_from_a_trusted_peer_raises
    proxy = Proxy.new(Proxy::FORWARDED, ["10.0.0.1"])

    assert_rule("FORWARDED-NODE") { proxy.client_address("10.0.0.1", fields(["forwarded", "for=not-an-address"])) }
    assert_equal "198.51.100.7", proxy.client_address("198.51.100.7", fields(["forwarded", "for=not-an-address"]))
    assert_rule("XFF-ADDRESS") { Proxy.new(Proxy::X_FORWARDED_FOR, ["10.0.0.1"]).client_address("10.0.0.1", fields(["x-forwarded-for", "a.b"])) }
  end
  # The list takes prefixes, and an address is matched by value.
  def test_prefixes_of_trusted_proxies
    proxy = Proxy.new(Proxy::FORWARDED, ["10.0.0.0/8", "2001:db8:1::/48", "0:0:0:0:0:0:0:1"])
    forwarded = fields(["forwarded", "for=203.0.113.9"])

    assert_equal "203.0.113.9", proxy.client_address("10.200.3.4", forwarded)
    assert_equal "11.0.0.1", proxy.client_address("11.0.0.1", forwarded)
    assert_equal "203.0.113.9", proxy.client_address("2001:db8:1:ffff::2", forwarded)
    assert_equal "2001:db8:2::2", proxy.client_address("2001:db8:2::2", forwarded)
    assert_equal "203.0.113.9", proxy.client_address("::1", forwarded)
  end

  # Each proxy of the chain inside a prefix is passed over.
  def test_a_chain_of_proxies_inside_a_prefix
    proxy = Proxy.new(Proxy::FORWARDED, ["10.0.0.0/8", "2001:db8::/32"])
    chain = fields(["forwarded", "for=198.51.100.7, for=\"[2001:DB8::5]\", for=10.9.9.9"])

    assert_equal "198.51.100.7", proxy.client_address("10.0.0.1", chain)
    proxy = Proxy.new(Proxy::X_FORWARDED_FOR, ["10.0.0.0/8", "2001:db8::/32"])

    assert_equal "198.51.100.7", proxy.client_address("10.0.0.1", fields(["x-forwarded-for", "198.51.100.7, 2001:db8::5, 10.9.9.9"]))
  end

  def test_a_malformed_entry_is_refused_at_configuration
    error = assert_rule("PROXY-ADDRESS") { Proxy.new(Proxy::FORWARDED, ["10.0.0.1", "10.0.0.0/40"]) }

    assert_includes error.message, "\"10.0.0.0/40\""
  end

  def test_proxy_v2_cmd_proxy_unspec_and_unix_return_nil_not_proxy_ip
    unspec_hdr = Tana::Server::ProxyV2::SIGNATURE + [0x21, 0x00, 0].pack("CCn")
    assert_nil Tana::Server::ProxyV2.parse(unspec_hdr, "", "127.0.0.1"), "CMD_PROXY + FAM_UNSPEC assigned proxy's own IP"

    unix_hdr = Tana::Server::ProxyV2::SIGNATURE + [0x21, 0x31, 216].pack("CCn")
    assert_nil Tana::Server::ProxyV2.parse(unix_hdr, "\0".b * 216, "127.0.0.1"), "CMD_PROXY + FAM_UNIX_STREAM assigned proxy's own IP"
  end
end
