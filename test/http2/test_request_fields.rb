require "support/captures_helper"
require "tana/http2/request_fields"

class TestRequestFields < Minitest::Test
  include CapturesTest

  GET = [[":method", "GET"], [":scheme", "http"], [":authority", "example.com"], [":path", "/"]].freeze

  def fields(pairs)
    block = Tana::HTTP2::HPACK::Block.new
    pairs.each { |name, value| block.add_strings(name, value) }
    Tana::Fields.new(block)
  end

  def check(pairs)
    Tana::HTTP2::RequestFields.check(fields(pairs))
  end

  def refute_request(rule, pairs)
    assert_rule(rule) { check(pairs) }
  end

  def test_a_request_without_content_length
    assert_equal(-1, check(GET))
    assert_equal(-1, check(GET + [["accept", "*/*"], ["x-custom", "v"], ["te", "trailers"], ["cookie", "a=1"], ["cookie", "b=2"]]))
  end

  def test_value_checks_preserve_field_boundaries_and_error_order
    prefix = GET + [["x-note", "a" * 80], ["x-empty", ""]]
    assert_equal(-1, check(prefix + [["x-text", "a\tb\xff".b]]))
    [" value", "value ", "\tvalue", "value\t"].each do |value|
      refute_request("REQUEST-FIELD-WHITESPACE", prefix + [["x-text", value]])
    end
    [0, 8, 10, 13, 31, 127].each do |byte|
      refute_request("REQUEST-FIELD-VALUE", prefix + [["x-text", "a#{byte.chr}b"]])
    end
    refute_request("REQUEST-FIELD-WHITESPACE", prefix + [["x-first", " "], ["x-next", "\n"]])
  end

  def test_method_and_scheme_syntax
    ["", "G E\tT", "GET /x HTTP/1.1", "X/Y"].each do |method|
      refute_request("REQUEST-METHOD", [[":method", method], *GET.drop(1)])
    end
    ["", "2http", "http:", "javascript", "a+b.c-3"].each do |scheme|
      refute_request("REQUEST-SCHEME", [GET.first, [":scheme", scheme], *GET.drop(2)])
    end
    assert_equal(-1, check([[":method", "X+Y"], [":scheme", "https"], *GET.drop(2)]))
  end

  def test_content_length
    assert_equal 0, check(GET + [["content-length", "0"]])
    assert_equal 1_048_576, check(GET + [["content-length", "1048576"]])
    assert_equal 999_999_999_999_999_999, check(GET + [["content-length", "9" * 18]])
    ["", "1 ", "+1", "-1", "1,1", "0x10", "1.0", "9" * 19].each do |value|
      refute_request("REQUEST-CONTENT-LENGTH", GET + [["content-length", value], ["x", "y"]]) unless value == "1 "
    end
    refute_request("REQUEST-FIELD-WHITESPACE", GET + [["content-length", "1 "]])
    refute_request("FIELDS-SINGLETON-REPEATED", GET + [["content-length", "1"], ["content-length", "1"]])
  end

  # RFC 9113 8.3 and 8.3.1
  def test_pseudo_header_fields
    refute_request("REQUEST-PSEUDO-MISSING", GET.reject { |name, _| name == ":method" })
    refute_request("REQUEST-PSEUDO-MISSING", GET.reject { |name, _| name == ":scheme" })
    refute_request("REQUEST-PSEUDO-MISSING", GET.reject { |name, _| name == ":path" })
    refute_request("REQUEST-PSEUDO-ORDER", [[":method", "GET"], [":scheme", "http"], ["accept", "*/*"], [":path", "/"]])
    refute_request("REQUEST-PSEUDO-UNKNOWN", GET + [[":status", "200"]])
    refute_request("REQUEST-PSEUDO-UNKNOWN", [[":foo", "bar"]] + GET)
    refute_request("FIELDS-PSEUDO-REPEATED", GET + [[":path", "/"]])
    assert_equal(-1, check(GET.reject { |name, _| name == ":authority" } + [["host", "example.com"]]))
    refute_request("REQUEST-HOST-MISSING", GET.reject { |name, _| name == ":authority" })
  end

  # The HTTP check of HAProxy sends no Host header.
  def test_health_path_passes_with_no_host
    up = [[":method", "GET"], [":scheme", "http"], [":path", "/up"]]

    assert_equal(-1, Tana::HTTP2::RequestFields.check(fields(up), "/up"))
    assert_rule("REQUEST-HOST-MISSING") { Tana::HTTP2::RequestFields.check(fields(up), "/health") }
    assert_rule("REQUEST-HOST-MISSING") { Tana::HTTP2::RequestFields.check(fields(up), "") }
    assert_rule("REQUEST-HOST-MISSING") { Tana::HTTP2::RequestFields.check(fields([[":method", "GET"], [":scheme", "http"], [":path", "/up?x"]]), "/up") }
    assert_rule("REQUEST-AUTHORITY-SYNTAX") { Tana::HTTP2::RequestFields.check(fields(up + [["host", "[]"]]), "/up") }
  end

  # RFC 9110 7.2 and RFC 3986 3.2.2, with the hosts a browser sends
  # after WHATWG URL host parsing.
  def test_authority_syntax
    without = GET.reject { |name, _| name == ":authority" }
    ["example.com", "EXAMPLE.com", "a", "my_host.internal", "xn--caf-dma.example", "127.0.0.1", "example.com:8080", "example.com:0",
     "example.com:65535", "[::1]", "[2001:db8::1]:8443", "[::ffff:192.0.2.1]", "localhost:9292", "a.b."].each do |value|
      assert_equal(-1, check(without + [[":authority", value]]), value)
      assert_equal(-1, check(without + [["host", value]]), value)
    end
    ["", "[]", "[::1", "::1", "[:::]", "[::1]x", "[fe80::1%25en0]", "example.com:", "example.com:65536", "example.com:123456",
     "example.com:8a", "example.com:80:80", "exa mple.com", "example.com/", "caf\u00e9.example", "caf%C3%A9.example", "a,b", ":80"].each do |value|
      refute_request("REQUEST-AUTHORITY-SYNTAX", without + [[":authority", value]])
      refute_request("REQUEST-AUTHORITY-SYNTAX", without + [["host", value]])
    end
    refute_request("REQUEST-AUTHORITY-USERINFO", without + [["host", "user@example.com"]])
  end

  def test_path
    assert_equal(-1, check([[":method", "OPTIONS"], [":scheme", "http"], [":path", "*"], ["host", "example.com"]]))
    assert_equal(-1, check([[":method", "GET"], [":scheme", "https"], [":path", "/a/b?c=d&e=%20"], ["host", "example.com"]]))
    refute_request("REQUEST-PATH-EMPTY", [[":method", "GET"], [":scheme", "http"], [":path", ""]])
    refute_request("REQUEST-PATH-FORM", [[":method", "GET"], [":scheme", "http"], [":path", "*"]])
    refute_request("REQUEST-PATH-FORM", [[":method", "GET"], [":scheme", "http"], [":path", "http://example.com/"]])
    refute_request("REQUEST-PATH-FORM", [[":method", "OPTIONS"], [":scheme", "http"], [":path", "**"]])
  end

  def test_origin_equivalence
    assert_equal(-1, check(GET + [["host", "EXAMPLE.com"]]))
    assert_equal(-1, check(GET + [["host", "example.com:80"]]))
    https = [GET.first, [":scheme", "https"], [":authority", "[ABCD::1]:443"], GET.last]
    assert_equal(-1, check(https + [["host", "[abcd::1]"]]))
    refute_request("REQUEST-HOST-MISMATCH", https + [["host", "[abcd::1]:80"]])
    refute_request("REQUEST-HOST-MISMATCH", GET + [["host", "example.com:443"]])
    refute_request("REQUEST-AUTHORITY-SYNTAX", [[":method", "CONNECT"], [":authority", "x:"]])
  end

  def test_path_requires_percent_encoded_non_ascii
    (0xa0..0xff).each do |byte|
      refute_request("REQUEST-PATH-FORM", GET.take(3) + [[":path", "/".b << byte]])
    end
    assert_equal(-1, check(GET.take(3) + [[":path", "/%C3%A9"]]))
  end

  def test_authority_and_host
    assert_equal(-1, check(GET + [["host", "example.com"]]))
    refute_request("REQUEST-HOST-MISMATCH", GET + [["host", "other.example"]])
    refute_request("REQUEST-HOST-MISMATCH", GET + [["host", "example.co"]])
    refute_request("REQUEST-AUTHORITY-USERINFO", [[":method", "GET"], [":scheme", "http"], [":authority", "user@example.com"], [":path", "/"]])
    refute_request("FIELDS-SINGLETON-REPEATED", GET + [["host", "example.com"], ["host", "example.com"]])
  end

  # RFC 9113 8.2.1
  def test_field_names
    refute_request("REQUEST-FIELD-NAME", GET + [["X-Upper", "v"]])
    refute_request("REQUEST-FIELD-NAME", GET + [["x y", "v"]])
    refute_request("REQUEST-FIELD-NAME", GET + [["x:y", "v"]])
    refute_request("REQUEST-FIELD-NAME", GET + [["x\x7f", "v"]])
    refute_request("REQUEST-FIELD-NAME", GET + [["caf\xc3\xa9".b, "v"]])
    refute_request("REQUEST-FIELD-NAME", GET + [["", "v"]])
    refute_request("REQUEST-FIELD-UNDERSCORE", GET + [["x_under", "1"]])
    assert_equal(-1, check(GET + [["x-ok.1~", "v"]]))
  end

  # RFC 9113 8.2.1
  def test_field_values
    refute_request("REQUEST-FIELD-VALUE", GET + [["x-a", "a\0b"]])
    refute_request("REQUEST-FIELD-VALUE", GET + [["x-a", "a\nb"]])
    refute_request("REQUEST-FIELD-VALUE", GET + [["x-a", "a\rb"]])
    refute_request("REQUEST-FIELD-VALUE", GET + [["x-a", "a\x01b"]])
    refute_request("REQUEST-FIELD-VALUE", GET + [["x-a", "a\x7fb"]])
    refute_request("REQUEST-FIELD-VALUE", [[":method", "GET"], [":scheme", "http"], [":path", "/a\nb"]])
    refute_request("REQUEST-FIELD-WHITESPACE", GET + [["x-a", " a"]])
    refute_request("REQUEST-FIELD-WHITESPACE", GET + [["x-a", "a\t"]])
    assert_equal(-1, check(GET + [["x-a", "a \t b"], ["x-b", ""], ["x-c", "caf\xc3\xa9".b], ["x-d", "\xff".b]]))
  end

  # RFC 9113 8.2.2
  def test_connection_specific_fields
    ["connection", "keep-alive", "proxy-connection", "transfer-encoding", "upgrade"].each do |name|
      refute_request("REQUEST-CONNECTION-FIELD", GET + [[name, "x"]])
    end
    refute_request("REQUEST-TE", GET + [["te", "gzip"]])
    refute_request("REQUEST-TE", GET + [["te", "trailers, gzip"]])
  end

  # RFC 9113 8.5 and RFC 8441 section 4
  def test_connect
    extended = [[":method", "CONNECT"], [":scheme", "https"], [":authority", "example.com"], [":path", "/cable"], [":protocol", "websocket"]]

    assert_equal(-1, check(extended + [["sec-websocket-version", "13"]]))
    refute_request("REQUEST-CONNECT", extended.reject { |name, _| name == ":path" })
    refute_request("REQUEST-CONNECT", extended.reject { |name, _| name == ":scheme" })
    refute_request("REQUEST-CONNECT", extended.reject { |name, _| name == ":authority" })
    refute_request("REQUEST-CONNECT", extended.take(4) + [[":protocol", ""]])
    refute_request("REQUEST-CONNECT", GET + [[":protocol", "websocket"]])
    refute_request("REQUEST-CONNECT-PLAIN", [[":method", "CONNECT"], [":authority", "example.com:443"]])
    refute_request("REQUEST-CONNECT", [[":method", "CONNECT"], [":authority", "example.com:443"], [":path", "/"]])
    refute_request("REQUEST-CONNECT", [[":method", "CONNECT"]])
  end

  def test_trailers
    Tana::HTTP2::RequestFields.check_trailers(fields([["grpc-status", "0"], ["x-checksum", "abc"]]))
    assert_rule("REQUEST-TRAILER-PSEUDO") { Tana::HTTP2::RequestFields.check_trailers(fields([[":path", "/"]])) }
    assert_rule("REQUEST-FIELD-NAME") { Tana::HTTP2::RequestFields.check_trailers(fields([["X-A", "b"]])) }
    assert_rule("REQUEST-FIELD-VALUE") { Tana::HTTP2::RequestFields.check_trailers(fields([["x-a", "b\n"]])) }
  end

  def test_malformed_rules_and_narrower_rules
    refute Tana::HTTP2::RequestFields.malformed?("FIELDS-SINGLETON-REPEATED")
    refute Tana::HTTP2::RequestFields.malformed?("REQUEST-FIELD-UNDERSCORE")
    assert Tana::HTTP2::RequestFields.malformed?("REQUEST-FIELD-NAME")
    assert Tana::HTTP2::RequestFields.malformed?("FIELDS-PSEUDO-REPEATED")
  end

  # curl sends a raw UTF-8 query in the typed form capture.
  def test_captures
    refused = Hash.new(0)
    Dir.glob(File.join(CAPTURES, "*.txt")).sort.each do |path|
      name = File.basename(path, ".txt")
      replay(name).requests.each do |request|
        length = Tana::HTTP2::RequestFields.check(request.fields)
        assert_includes [-1, request.data_length], length, name unless name.end_with?("-repeat")
      rescue Tana::Error => e
        assert name.end_with?("-repeat") || (name == "curl-forms" && request.fields[":path"].start_with?("/curl/typed?")), "#{name}: #{e.rule}: #{e.message}"
        refused["#{name} #{e.rule}"] += 1
      end
    end

    assert_equal(
      {
        "caddy-repeat FIELDS-SINGLETON-REPEATED" => 2,
        "caddy-repeat REQUEST-FIELD-WHITESPACE" => 1,
        "curl-forms REQUEST-PATH-FORM" => 1,
        "curl-repeat FIELDS-SINGLETON-REPEATED" => 2, "curl-repeat REQUEST-FIELD-UNDERSCORE" => 1,
        "curl-repeat REQUEST-FIELD-WHITESPACE" => 1, "haproxy-repeat FIELDS-SINGLETON-REPEATED" => 2,
        "haproxy-repeat REQUEST-FIELD-UNDERSCORE" => 2, "nginx-repeat FIELDS-SINGLETON-REPEATED" => 2,
        "nginx-repeat REQUEST-FIELD-WHITESPACE" => 1,
      },
      refused,
    )
  end

  def test_fragment_and_sensitive_trailers
    refute_request("REQUEST-PATH-FORM", GET.take(3) + [[":path", "/a#b"]])
    assert_equal(-1, check(GET.take(3) + [[":path", "/a%23b"]]))
    %w[host authorization content-length proxy-authorization cookie forwarded x-forwarded-host].each do |name|
      assert_rule("REQUEST-TRAILER-FIELD") { Tana::HTTP2::RequestFields.check_trailers(fields([[name, "x"]])) }
    end
  end
end
