require "test_helper"
require "tana/field_value/forwarded"

class TestForwarded < Minitest::Test
  include TanaTest

  # haproxy-plain.txt: HAProxy 3.5.0, option forwarded proto host for.
  HAPROXY_V4 = "proto=http;host=\"127.0.0.1:47381\";for=127.0.0.1".freeze
  # nginx-plain.txt: nginx 1.31.10 with a configured forwarded field.
  NGINX_V4 = "for=127.0.0.1;proto=http;host=\"127.0.0.1:47382\"".freeze
  # Captures of boxcar (HAProxy 3.4.8 and nginx 1.31.10, 2026-11-25).
  HAPROXY_V6 = "proto=http;host=\"[::1]:29293\";for=\"[::1]\"".freeze
  HAPROXY_HOST = "proto=http;host=\"example.test:8443\";for=127.0.0.1".freeze
  HAPROXY_HOST_NO_PORT = "proto=http;host=\"example.test\";for=127.0.0.1".freeze
  HAPROXY_APPENDED = "for=192.0.2.60;proto=https,proto=http;host=\"127.0.0.1:29293\";for=127.0.0.1".freeze
  HAPROXY_TWO_FIELDS = "for=192.0.2.60, for=\"[2001:db8::1]:4711\",proto=http;host=\"127.0.0.1:29293\";for=127.0.0.1".freeze
  NGINX_V6 = "for=\"[::1]\";proto=http;host=\"[::1]:8081\"".freeze
  NGINX_V6_UNQUOTED = "for=::1;proto=http;host=\"[::1]:29294\"".freeze

  def setup
    @parser = Tana::FieldValue::Forwarded.new
  end

  def parse(value)
    count = @parser.parse(value)
    assert_equal count, @parser.count
    count
  end

  # [for, by, proto, host] of the element at index.
  def element(index)
    [@parser.for(index), @parser.by(index), @parser.proto(index), @parser.host(index)]
  end

  def for_address(value)
    @parser.for_address(parse(value) - 1)
  end

  def refute_forwarded(rule, value)
    assert_rule(rule) { @parser.parse(value) }
    assert_equal 0, @parser.count
  end

  def test_haproxy
    assert_equal 1, parse(HAPROXY_V4)
    assert_equal ["127.0.0.1", nil, "http", "127.0.0.1:47381"], element(0)
    assert_equal "127.0.0.1", @parser.for_address(0)
  end

  def test_nginx
    assert_equal 1, parse(NGINX_V4)
    assert_equal ["127.0.0.1", nil, "http", "127.0.0.1:47382"], element(0)
    assert_equal "127.0.0.1", @parser.for_address(0)
  end

  def test_ipv6_client
    assert_equal 1, parse(NGINX_V6)
    assert_equal ["[::1]", nil, "http", "[::1]:8081"], element(0)
    assert_equal "::1", @parser.for_address(0)
    assert_equal 1, parse(HAPROXY_V6)
    assert_equal ["[::1]", nil, "http", "[::1]:29293"], element(0)
    assert_equal "::1", @parser.for_address(0)
    assert_equal "::1", for_address("for=\"[::1]\"")
  end

  def test_host_names
    parse(HAPROXY_HOST)
    assert_equal "example.test:8443", @parser.host(0)
    parse(HAPROXY_HOST_NO_PORT)
    assert_equal "example.test", @parser.host(0)
    parse("host=example.test")
    assert_equal "example.test", @parser.host(0)
    parse("host=\"xn--bcher-kva.example:80\";proto=https")
    assert_equal "xn--bcher-kva.example:80", @parser.host(0)
    parse("host=\"a%2Fb_c~d!$&'()*+,;=\"")
    assert_equal "a%2Fb_c~d!$&'()*+,;=", @parser.host(0)
    parse("host=\"[2001:db8::1]\"")
    assert_equal "[2001:db8::1]", @parser.host(0)
    parse("host=192.0.2.1")
    assert_equal "192.0.2.1", @parser.host(0)
  end

  def test_the_proxy_element_is_the_last_element
    assert_equal 2, parse(HAPROXY_APPENDED)
    assert_equal ["192.0.2.60", nil, "https", nil], element(0)
    assert_equal ["127.0.0.1", nil, "http", "127.0.0.1:29293"], element(1)
    assert_equal "127.0.0.1", @parser.for_address(1)
  end

  def test_right_to_left
    assert_equal 3, parse(HAPROXY_TWO_FIELDS)
    seen = []
    i = @parser.count - 1
    while i >= 0
      seen << @parser.for_address(i)
      i -= 1
    end

    assert_equal ["127.0.0.1", "2001:db8::1", "192.0.2.60"], seen
    assert_equal "[2001:db8::1]:4711", @parser.for(1)
    assert_nil @parser.proto(1)
    assert_nil @parser.host(0)
  end

  # RFC 7239 section 4, 6 and 6.3.
  def test_rfc_examples
    parse("for=\"_gazonk\"")
    assert_equal ["_gazonk", nil, nil, nil], element(0)
    assert_nil @parser.for_address(0)

    parse("For=\"[2001:db8:cafe::17]:4711\"")
    assert_equal "[2001:db8:cafe::17]:4711", @parser.for(0)
    assert_equal "2001:db8:cafe::17", @parser.for_address(0)

    parse("for=192.0.2.60;proto=http;by=203.0.113.43")
    assert_equal ["192.0.2.60", "203.0.113.43", "http", nil], element(0)

    assert_equal 2, parse("for=192.0.2.43, for=198.51.100.17")
    assert_equal "192.0.2.43", @parser.for(0)
    assert_equal "198.51.100.17", @parser.for(1)

    assert_equal "192.0.2.43", for_address("for=\"192.0.2.43:47011\"")
    assert_equal "2001:db8:cafe::17", for_address("for=\"[2001:db8:cafe::17]:47011\"")

    assert_equal 2, parse("for=_hidden, for=_SEVKISEK")
    assert_equal "_hidden", @parser.for(0)
    assert_equal "_SEVKISEK", @parser.for(1)
  end

  def test_for_address
    assert_equal "192.0.2.43", for_address("for=192.0.2.43")
    assert_equal "192.0.2.43", for_address("for=\"192.0.2.43\"")
    assert_equal "192.0.2.43", for_address("for=\"192.0.2.43:_port\"")
    assert_equal "2001:db8::1", for_address("for=\"[2001:db8::1]:4711\"")
    assert_equal "::1", for_address("for=\"[::1]:_port\"")
    assert_equal "::ffff:192.0.2.1", for_address("for=\"[::ffff:192.0.2.1]\"")
    assert_equal "2001:db8:0:0:0:0:0:1", for_address("for=\"[2001:db8:0:0:0:0:0:1]\"")
    assert_equal "2001:DB8::A", for_address("for=\"[2001:DB8::A]\"")
    assert_nil for_address("for=unknown")
    assert_nil for_address("for=UNKNOWN")
    assert_nil for_address("for=\"unknown:80\"")
    assert_nil for_address("for=_hidden")
    assert_nil for_address("for=\"_hidden:_port\"")
    assert_nil for_address("proto=http")
    assert_nil for_address("by=192.0.2.1")
  end

  def test_by
    parse("by=\"[2001:db8::2]:443\";for=unknown")
    assert_equal ["unknown", "[2001:db8::2]:443", nil, nil], element(0)
    parse("by=_proxy1")
    assert_equal "_proxy1", @parser.by(0)
  end

  def test_parameter_names_ignore_case
    parse("FOR=192.0.2.1;By=192.0.2.2;PROTO=https;hOsT=example.test")
    assert_equal ["192.0.2.1", "192.0.2.2", "https", "example.test"], element(0)
  end

  def test_proto
    parse("proto=https")
    assert_equal "https", @parser.proto(0)
    parse("proto=\"http\"")
    assert_equal "http", @parser.proto(0)
  end

  def test_extension_parameters
    parse("for=192.0.2.1;secret=x;other=\"a b;c,d=\"")
    assert_equal ["192.0.2.1", nil, nil, nil], element(0)
    parse("secret=\"\";format=192.0.2.1")
    assert_equal [nil, nil, nil, nil], element(0)
    assert_equal 1, parse("a=1;a=2")
  end

  def test_list_whitespace
    assert_equal 3, parse(" for=192.0.2.1 ,\tfor=192.0.2.2\t, for=192.0.2.3 ")
    assert_equal "192.0.2.3", @parser.for(2)
  end

  def test_readers_outside_the_elements
    parse(HAPROXY_V4)
    assert_equal [nil, nil, nil, nil], element(1)
    assert_equal [nil, nil, nil, nil], element(-1)
    assert_nil @parser.for_address(1)
    assert_nil @parser.for_address(-1)
    assert_nil @parser.for_address(16)
  end

  def test_reuse
    parse("for=192.0.2.1;by=192.0.2.2;proto=https;host=a.test, for=192.0.2.3;by=192.0.2.4;proto=https;host=b.test")
    assert_equal ["192.0.2.3", "192.0.2.4", "https", "b.test"], element(1)

    assert_equal 1, parse("proto=http")
    assert_equal [nil, nil, "http", nil], element(0)
    assert_nil @parser.for_address(0)
    assert_equal [nil, nil, nil, nil], element(1)

    assert_equal 2, parse("secret=1, host=c.test")
    assert_equal [nil, nil, nil, nil], element(0)
    assert_equal [nil, nil, nil, "c.test"], element(1)
  end

  def test_count_after_an_error
    parse(HAPROXY_APPENDED)
    refute_forwarded("FORWARDED-PROTO", "for=192.0.2.1, proto=ftp")
    assert_equal [nil, nil, nil, nil], element(0)
    assert_nil @parser.for_address(0)
  end

  def test_element_limit
    assert_equal 16, parse((["for=192.0.2.1"] * 16).join(","))
    assert_equal "192.0.2.1", @parser.for(15)
    refute_forwarded("FORWARDED-ELEMENTS", (["for=192.0.2.1"] * 17).join(","))
  end

  def test_length_limit
    value = "for=\"_#{"x" * 2041}\""

    assert_equal 2048, value.bytesize
    assert_equal 1, parse(value)
    refute_forwarded("FORWARDED-LENGTH", "for=\"_#{"x" * 2042}\"")
  end

  def test_empty_element
    ["", " ", ",", ", ,"].each do |value|
      assert_equal 0, parse(value)
    end
    ["for=192.0.2.1,", ",for=192.0.2.1", " , for=192.0.2.1 , "].each do |value|
      assert_equal 1, parse(value)
      assert_equal "192.0.2.1", @parser.for(0)
    end
    ["for=192.0.2.1, ,for=192.0.2.2", "for=192.0.2.1,,for=192.0.2.2"].each do |value|
      assert_equal 2, parse(value)
      assert_equal "192.0.2.1", @parser.for(0)
      assert_equal "192.0.2.2", @parser.for(1)
    end
    assert_equal 1, parse(("," * 16) + "for=192.0.2.1")
    refute_forwarded("FORWARDED-EMPTY-ELEMENT", ("," * 17) + "for=192.0.2.1")
    refute_forwarded("FORWARDED-EMPTY-ELEMENT", "for=192.0.2.1" + ("," * 17))
  end

  def test_empty_pair
    [";", "for=192.0.2.1;", ";for=192.0.2.1", "for=192.0.2.1;;proto=http", "for=192.0.2.1;,proto=http", "for=192.0.2.1; proto=http"].each do |value|
      refute_forwarded("FORWARDED-EMPTY-PAIR", value)
    end
  end

  def test_syntax
    [
      "for = 192.0.2.1", "for =192.0.2.1", "for= 192.0.2.1", "for=192.0.2.1 ;proto=http", "for=", "for=;proto=http",
      "=192.0.2.1", "for", "for;proto=http", "for=\"_x\"y", "for=192.0.2.1 proto=http", "for=_a@b", "(for)=_a",
      "for=192.0.2.1\n", "för=_a",
    ].each do |value|
      refute_forwarded("FORWARDED-SYNTAX", value)
    end
  end

  def test_quoted_string
    ["for=\"[::1]", "for=\"", "for=\"_a\u007f\"", "for=\"_a\n\"", "secret=\"\u0000\""].each do |value|
      refute_forwarded("FORWARDED-QUOTED-STRING", value)
    end
  end

  def test_quoted_pair
    ["for=\"[::1\\]\"", "for=\"_a\\\"b\"", "secret=\"a\\\\b\""].each do |value|
      refute_forwarded("FORWARDED-QUOTED-PAIR", value)
    end
  end

  def test_obs_text
    refute_forwarded("FORWARDED-OBS-TEXT", "for=\"_café\"")
    refute_forwarded("FORWARDED-OBS-TEXT", binary("secret=\"\xff\""))
  end

  def test_repeated_parameter
    ["for=192.0.2.1;for=192.0.2.2", "for=192.0.2.1;FOR=192.0.2.2", "proto=http;for=_a;proto=http", "host=a.test;by=_b;host=a.test", "by=_a;by=_a"].each do |value|
      refute_forwarded("FORWARDED-REPEATED", value)
    end
  end

  def test_unquoted_node
    [NGINX_V6_UNQUOTED, "for=192.0.2.1:80", "for=[::1]", "for=2001:db8::1", "host=example.test:8443", "by=_a:_b", "for=_a]"].each do |value|
      refute_forwarded("FORWARDED-UNQUOTED", value)
    end
  end

  def test_node
    [
      "for=256.1.1.1", "for=01.2.3.4", "for=1.2.3", "for=\"::1\"", "for=\"[1::2::3]\"", "for=\"[1:2:3:4:5:6:7:8:9]\"",
      "for=\"[fe80::1%25en0]\"", "for=\"192.0.2.1:123456\"", "for=\"192.0.2.1:\"", "for=\"192.0.2.1:80:80\"",
      "for=example.test", "for=\"\"", "for=\"[::1\"", "for=\"[::1]x\"", "for=\"[::1]:\"", "for=\"[192.0.2.1]\"",
      "for=_", "for=\"_a b\"", "for=\"192.0.2.1:_\"", "for=\"192.0.2.1:8a\"", "for=unknown1", "for=\" 192.0.2.1\"",
      "by=example.test", "by=\"[::1]:99999x\"",
    ].each do |value|
      refute_forwarded("FORWARDED-NODE", value)
    end
  end

  def test_proto_values
    ["proto=ftp", "proto=HTTP", "proto=Https", "proto=h", "proto=httpss", "proto=\"\"", "proto=\"http \"", "proto=ws"].each do |value|
      refute_forwarded("FORWARDED-PROTO", value)
    end
  end

  def test_host_values
    [
      "host=\"a b\"", "host=\"\"", "host=\":80\"", "host=\"example.test:\"", "host=\"example.test:123456\"",
      "host=\"example.test:8a\"", "host=\"example.test:80:80\"", "host=\"[::1\"", "host=\"[::1]80\"", "host=\"[::g]\"",
      "host=\"[v1.x]\"", "host=\"a/b\"", "host=\"user@example.test\"", "host=\"a%2\"", "host=\"a%zz\"", "host=\"a?b\"",
    ].each do |value|
      refute_forwarded("FORWARDED-HOST", value)
    end
  end

  def test_error_message
    error = assert_rule("FORWARDED-NODE") { @parser.parse("proto=http;for=example.test") }

    assert_equal "Forwarded: the value at byte 15 is not a node (RFC 7239 section 6)", error.message
  end
end
