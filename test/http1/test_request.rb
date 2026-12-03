require "test_helper"
require "tana/fields"
require "tana/http1/request"
require "tana/http2/request_fields"

class TestHTTP1Request < Minitest::Test
  include TanaTest

  SAMPLE_KEY = "dGhlIHNhbXBsZSBub25jZQ==".freeze

  def parse(raw, scheme: "http", max_length: Tana::HTTP1::Request::MAX_LENGTH, health_path: "")
    size = Tana::HTTP1::Request.size(raw, max_length)
    assert_operator size, :>, 0
    parser = Tana::HTTP1::Request.new
    fields = parser.parse_fields(raw, size, scheme, max_length, health_path)
    [parser, fields, size]
  end

  def test_parse_fields_preserves_request_policy
    assert_rule("REQUEST-CONNECT") { parse("CONNECT / HTTP/1.1\r\nHost: a\r\n\r\n") }
    assert_rule("REQUEST-FIELD-UNDERSCORE") { parse("GET / HTTP/1.1\r\nHost: a\r\nX_Test: ok\r\n\r\n") }
    assert_rule("REQUEST-SCHEME") { parse("GET / HTTP/1.1\r\nHost: a\r\n\r\n", scheme: "other") }
    assert_rule("REQUEST-AUTHORITY-SYNTAX") { parse("GET / HTTP/1.1\r\nHost: a:bad\r\n\r\n") }
    assert_rule("FIELDS-SINGLETON-REPEATED") { parse("GET / HTTP/1.1\r\nHost: a\r\nContent-Type: a\r\nContent-Type: b\r\n\r\n") }
  end

  def test_field_names_in_any_case_have_the_same_id
    %w[User-Agent user-agent USER-AGENT uSER-agent].each do |name|
      _, fields, = parse("GET / HTTP/1.1\r\nHost: a\r\n#{name}: x\r\n\r\n")
      assert_equal "x", fields.get(Tana::HTTP2::FieldName.id("user-agent"))
    end
  end

  def test_unlisted_field_names_are_lowercased
    _, fields, = parse("GET / HTTP/1.1\r\nHost: a\r\nX-Custom-ID: Ab\r\nx-plain: Cd\r\n\r\n")
    pairs = []
    fields.each { |name, value| pairs << [name, value] }
    assert_equal [["x-custom-id", "Ab"], ["x-plain", "Cd"]], pairs.last(2)
  end

  def test_control_bytes_in_values_after_listed_and_unlisted_names
    ["Accept", "X-Custom"].each do |name|
      (0..0x1f).to_a.push(0x7f).each do |byte|
        next if [0x09, 0x0a, 0x0d].include?(byte)

        raw = "GET / HTTP/1.1\r\nHost: a\r\n#{name}: b#{byte.chr}c\r\n\r\n".b
        assert_rule("HTTP1-FIELD-VALUE") { parse(raw) }
      end
      _, fields, = parse("GET / HTTP/1.1\r\nHost: a\r\n#{name}: b\tc\xff\r\n\r\n".b)
      assert_equal "b\tc\xff".b, fields[name]
    end
  end

  def test_whitespace_before_the_colon_of_a_listed_name_is_refused
    ["Accept : x", "Accept\t: x", " Accept: x", "Accept", ": x"].each do |line|
      assert_rule("HTTP1-FIELD-NAME") { parse("GET / HTTP/1.1\r\nHost: a\r\n#{line}\r\nX-Next: y\r\n\r\n") }
    end
  end

  def test_parsing_leaves_the_buffer_unchanged
    raw = "GET / HTTP/1.1\r\nHost: a\r\nX-Custom: Ab\r\n\r\nbody".b
    copy = raw.dup
    _, fields, size = parse(raw)
    raw.bytesplice(0, size, "")
    assert_equal "body", raw
    assert_equal ["a", "/", "Ab"], [fields[":authority"], fields[":path"], fields["x-custom"]]
    assert_equal copy.bytesize - 4, size
  end

  def test_size_finds_end_of_head
    assert_equal 0, Tana::HTTP1::Request.size("GET / HTTP/1.1\r\nHost: a\r\n")
    raw = "GET / HTTP/1.1\r\nHost: a\r\n\r\nbody"
    assert_equal raw.bytesize - 4, Tana::HTTP1::Request.size(raw)
    assert_rule("HTTP1-HEAD-LENGTH") { Tana::HTTP1::Request.size("a" * (Tana::HTTP1::Request::MAX_LENGTH + 1)) }
  end

  def test_head_boundary_across_reads
    head = "GET / HTTP/1.1\r\nHost: example.com\r\n\r\n".b
    limit = head.bytesize
    raw = head + ("x" * 1024)
    (1..4).each do |missing|
      scanned = limit - missing
      assert_equal 0, Tana::HTTP1::Request.size(head.byteslice(0, scanned), limit)
      assert_equal limit, Tana::HTTP1::Request.size(raw, limit, scanned)
      assert_rule("HTTP1-HEAD-LENGTH") { Tana::HTTP1::Request.size(raw, limit - 1, scanned) }
    end
    assert_rule("HTTP1-LINE-END") { Tana::HTTP1::Request.new.parse(raw, 15, "http") }
  end

  def test_small_and_large_heads_keep_their_own_field_bytes
    parser = Tana::HTTP1::Request.new
    values = ["a", "b" * 1024, "c"]
    fields = values.map do |value|
      raw = "GET / HTTP/1.1\r\nHost: example.test\r\nX-Test: #{value}\r\n\r\n".b
      parser.parse(raw, raw.bytesize, "http")
      Tana::Fields.new(parser.block)
    end
    assert_equal values, fields.map { |field| field["x-test"] }
    fields.each { |field| assert_equal Encoding::BINARY, field.block.bytes.encoding }
  end

  def test_field_storage_is_binary_for_utf8_input
    _, fields, = parse("GET / HTTP/1.1\r\nHost: a\r\nX-Label: café\r\n\r\n")
    assert_equal Encoding::BINARY, fields.block.bytes.encoding
    assert_equal "café".b, fields["x-label"]
  end

  def test_basic_http11_get
    raw = "GET /items?a=1 HTTP/1.1\r\nHost: example.test:8080\r\nUser-Agent: curl/8.7.1\r\nAccept: */*\r\n\r\n"
    parser, fields, size = parse(raw)

    assert_equal raw.bytesize, size
    assert_equal "HTTP/1.1", parser.version
    assert_equal 0, parser.content_length
    refute_predicate parser, :chunked?
    assert_predicate parser, :keep_alive?
    refute_predicate parser, :expect_continue?
    refute_predicate parser, :websocket?
    assert_equal "GET", fields[":method"]
    assert_equal "http", fields[":scheme"]
    assert_equal "example.test:8080", fields[":authority"]
    assert_equal "/items?a=1", fields[":path"]
    assert_equal "curl/8.7.1", fields["user-agent"]
    assert_nil fields["host"]
  end

  def test_http11_post_with_content_length
    raw = "POST /submit HTTP/1.1\r\nHost: example.test\r\nContent-Type: text/plain\r\nContent-Length: 11\r\n\r\nhello world"
    parser, fields, size = parse(raw)

    assert_equal raw.bytesize - 11, size
    assert_equal 11, parser.content_length
    refute_predicate parser, :chunked?
    assert_equal "POST", fields[":method"]
    assert_equal "11", fields["content-length"]
    assert_equal "text/plain", fields["content-type"]
  end

  def test_http11_chunked_request
    raw = "POST /upload HTTP/1.1\r\nHost: example.test\r\nTransfer-Encoding: Chunked\r\n\r\n"
    parser, fields, = parse(raw)

    assert_equal(-1, parser.content_length)
    assert_predicate parser, :chunked?
    assert_nil fields["transfer-encoding"]
    assert_nil fields["content-length"]
  end

  def test_options_asterisk_target
    raw = "OPTIONS * HTTP/1.1\r\nHost: example.test\r\n\r\n"
    parser, fields, = parse(raw)

    assert_equal "OPTIONS", fields[":method"]
    assert_equal "*", fields[":path"]
    assert_predicate parser, :keep_alive?
  end

  def test_http10_keep_alive_and_close
    close_raw = "GET / HTTP/1.0\r\nHost: example.test\r\n\r\n"
    parser, = parse(close_raw)
    assert_equal "HTTP/1.0", parser.version
    refute_predicate parser, :keep_alive?

    ka_raw = "GET / HTTP/1.0\r\nHost: example.test\r\nConnection: keep-alive\r\n\r\n"
    parser2, fields2, = parse(ka_raw)
    assert_equal "HTTP/1.0", parser2.version
    assert_predicate parser2, :keep_alive?
    assert_nil fields2["connection"]

    # HTTP/1.1 with Connection: close disables keep-alive.
    c11_raw = "GET / HTTP/1.1\r\nHost: example.test\r\nConnection: keep-alive, Close\r\n\r\n"
    parser3, = parse(c11_raw)
    refute_predicate parser3, :keep_alive?
  end

  def test_http10_without_host_allowed_for_health_path
    raw = "GET /up HTTP/1.0\r\n\r\n"
    parser, fields, = parse(raw, health_path: "/up")

    assert_equal "HTTP/1.0", parser.version
    assert_equal "/up", fields[":path"]
    assert_nil fields[":authority"]
  end

  def test_expect_100_continue_and_unknown_expect
    raw = "POST /big HTTP/1.1\r\nHost: example.test\r\nContent-Length: 5\r\nExpect: 100-Continue\r\n\r\n"
    parser, = parse(raw)
    assert_predicate parser, :expect_continue?

    bad = "POST /big HTTP/1.1\r\nHost: example.test\r\nContent-Length: 5\r\nExpect: 999-unknown\r\n\r\n"
    assert_rule("HTTP1-EXPECT") { parse(bad) }
  end

  def test_websocket_upgrade_parsed_as_extended_connect
    raw = "GET /cable HTTP/1.1\r\nHost: example.test\r\nUpgrade: WebSocket\r\nConnection: keep-alive, Upgrade\r\n" \
          "Sec-WebSocket-Key: #{SAMPLE_KEY}\r\nSec-WebSocket-Version: 13\r\n\r\n"
    parser, fields, = parse(raw, scheme: "https")

    assert_predicate parser, :websocket?
    assert_equal SAMPLE_KEY, parser.websocket_key
    refute_predicate parser, :keep_alive?
    assert_equal "CONNECT", fields[":method"]
    assert_equal "https", fields[":scheme"]
    assert_equal "websocket", fields[":protocol"]
    assert_equal "/cable", fields[":path"]
    assert_equal "example.test", fields[":authority"]
    assert_equal "13", fields["sec-websocket-version"]
    assert_nil fields["upgrade"]
    assert_nil fields["connection"]
    assert_nil fields["sec-websocket-key"]
  end

  def test_smuggling_and_malformed_requests_rejected
    cases = {
      # CL + TE smuggling (RFC 9112 6.3)
      "POST / HTTP/1.1\r\nHost: a\r\nContent-Length: 5\r\nTransfer-Encoding: chunked\r\n\r\n" => "HTTP1-CL-TE",
      # Duplicate Content-Length
      "POST / HTTP/1.1\r\nHost: a\r\nContent-Length: 5\r\nContent-Length: 5\r\n\r\n" => "HTTP1-CONTENT-LENGTH",
      # Bad Content-Length syntax
      "POST / HTTP/1.1\r\nHost: a\r\nContent-Length: +5\r\n\r\n" => "HTTP1-CONTENT-LENGTH",
      "POST / HTTP/1.1\r\nHost: a\r\nContent-Length: 5, 5\r\n\r\n" => "HTTP1-CONTENT-LENGTH",
      # Unsupported or duplicate Transfer-Encoding
      "POST / HTTP/1.1\r\nHost: a\r\nTransfer-Encoding: gzip, chunked\r\n\r\n" => "HTTP1-TRANSFER-ENCODING",
      "POST / HTTP/1.1\r\nHost: a\r\nTransfer-Encoding: chunked\r\nTransfer-Encoding: chunked\r\n\r\n" => "HTTP1-TRANSFER-ENCODING",
      "POST / HTTP/1.0\r\nHost: a\r\nTransfer-Encoding: chunked\r\n\r\n" => "HTTP1-TRANSFER-ENCODING",
      # Missing or duplicate Host on HTTP/1.1
      "GET / HTTP/1.1\r\n\r\n" => "HTTP1-HOST",
      "GET / HTTP/1.1\r\nHost: a\r\nHost: b\r\n\r\n" => "HTTP1-HOST",
      "GET / HTTP/1.1\r\nHost: \r\n\r\n" => "HTTP1-HOST",
      # Bare LF / CR
      "GET / HTTP/1.1\nHost: a\r\n\r\n" => "HTTP1-LINE-END",
      "GET / HTTP/1.1\rHost: a\r\n\r\n" => "HTTP1-LINE-END",
      # Folded header (obs-fold) and space before colon
      "GET / HTTP/1.1\r\nHost: a\r\nX-A: 1\r\n 2\r\n\r\n" => "HTTP1-FIELD-NAME",
      "GET / HTTP/1.1\r\nHost : a\r\n\r\n" => "HTTP1-FIELD-NAME",
      # Bad version / request line / target
      "GET / HTTP/2.0\r\nHost: a\r\n\r\n" => "HTTP1-VERSION",
      "GET / extra HTTP/1.1\r\nHost: a\r\n\r\n" => "HTTP1-REQUEST-LINE",
      "GET http://a/ HTTP/1.1\r\nHost: a\r\n\r\n" => "HTTP1-TARGET",
      "GET /a?b#c HTTP/1.1\r\nHost: a\r\n\r\n" => "HTTP1-TARGET",
      "GET * HTTP/1.1\r\nHost: a\r\n\r\n" => "HTTP1-TARGET",
      # Control char in value
      "GET / HTTP/1.1\r\nHost: a\r\nX-A: a\x00b\r\n\r\n" => "HTTP1-FIELD-VALUE",
      # Underscore in field name caught by RequestFields
      "GET / HTTP/1.1\r\nHost: a\r\nX_Bad: 1\r\n\r\n" => "REQUEST-FIELD-UNDERSCORE",
      # Bad WebSocket upgrade key or body
      "GET /ws HTTP/1.1\r\nHost: a\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: bad\r\n\r\n" => "HTTP1-WEBSOCKET-KEY",
      "GET /ws HTTP/1.1\r\nHost: a\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: #{SAMPLE_KEY}\r\nContent-Length: 5\r\n\r\n" => "HTTP1-BODY",
      "POST /ws HTTP/1.1\r\nHost: a\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: #{SAMPLE_KEY}\r\n\r\n" => "HTTP1-METHOD",
    }

    cases.each do |raw, rule|
      assert_rule(rule) { parse(raw) }
    end
  end

  def test_too_many_fields
    raw = "GET / HTTP/1.1\r\nHost: a\r\n" + ("X-A: 1\r\n" * 100) + "\r\n"
    assert_rule("HTTP1-FIELDS") { parse(raw) }
  end

  def test_te_filter_advances_and_normalizes
    reader = Thread.new { parse("GET / HTTP/1.1\r\nHost: x\r\nTE: gzip\r\nTE: Trailers\r\nX-After: yes\r\n\r\n") }
    assert reader.join(2), "TE filter did not advance"
    _, fields, = reader.value
    assert_equal "trailers", fields["te"]
    assert_equal "yes", fields["x-after"]
  ensure
    reader.kill if reader.alive?
  end

  def test_head_size_exact_boundaries_and_partial_crlf
    head = "GET / HTTP/1.1\r\nHost:a\r\n\r\n"
    assert_equal 26, head.bytesize
    # Exact max_length accepted even when followed by a large body.
    assert_equal 26, Tana::HTTP1::Request.size(head + ("b" * 100), 26)
    # One byte over max_length rejected.
    assert_rule("HTTP1-HEAD-LENGTH") { Tana::HTTP1::Request.size(head, 25) }
    # Partial CRLFCRLF splits return 0.
    (1...(head.bytesize)).each do |n|
      assert_equal 0, Tana::HTTP1::Request.size(head.byteslice(0, n), 26)
    end
  end

  def test_method_content_length_and_field_count_boundaries
    # Exact MAX_METHOD_LENGTH (32) accepted; 33 rejected.
    m32 = "A" * 32
    _, fields, = parse("#{m32} / HTTP/1.1\r\nHost: a\r\n\r\n")
    assert_equal m32, fields[":method"]
    assert_rule("HTTP1-REQUEST-LINE") { parse("#{"A" * 33} / HTTP/1.1\r\nHost: a\r\n\r\n") }

    # Exact MAX_CONTENT_LENGTH_DIGITS (18) and leading zeros accepted; 19 digits rejected.
    p_zero, = parse("POST / HTTP/1.1\r\nHost: a\r\nContent-Length: 0\r\n\r\n")
    assert_equal 0, p_zero.content_length
    p_lead, = parse("POST / HTTP/1.1\r\nHost: a\r\nContent-Length: \t 00042 \t\r\n\r\n")
    assert_equal 42, p_lead.content_length
    p_max, = parse("POST / HTTP/1.1\r\nHost: a\r\nContent-Length: #{"9" * 18}\r\n\r\n")
    assert_equal 999_999_999_999_999_999, p_max.content_length
    assert_rule("HTTP1-CONTENT-LENGTH") { parse("POST / HTTP/1.1\r\nHost: a\r\nContent-Length: #{"9" * 19}\r\n\r\n") }
    assert_rule("HTTP1-CONTENT-LENGTH") { parse("POST / HTTP/1.1\r\nHost: a\r\nContent-Length: \r\n\r\n") }

    # Exact MAX_FIELDS (100) accepted; 101 rejected.
    raw_100 = "GET / HTTP/1.1\r\nHost: a\r\n" + ("X-A: 1\r\n" * 99) + "\r\n"
    _, f100, = parse(raw_100)
    assert_equal "a", f100[":authority"]
    raw_101 = "GET / HTTP/1.1\r\nHost: a\r\n" + ("X-A: 1\r\n" * 100) + "\r\n"
    assert_rule("HTTP1-FIELDS") { parse(raw_101) }
  end

  def test_header_value_whitespace_empty_and_hop_by_hop_edge_cases
    raw = "GET /path HTTP/1.1\r\n" \
          "Host: [::1]:8080\r\n" \
          "X-Empty:\r\n" \
          "X-Spaces: \t a\tb \t \r\n" \
          "Keep-Alive: timeout=5\r\n" \
          "Proxy-Connection: keep-alive\r\n" \
          "Upgrade: h2c\r\n" \
          "Connection: , , Keep-Alive , \r\n" \
          "TE: gzip, trailers\r\n" \
          "\r\n"
    parser, fields, = parse(raw)

    assert_equal "[::1]:8080", fields[":authority"]
    assert_equal "", fields["x-empty"]
    assert_equal "a\tb", fields["x-spaces"]
    assert_nil fields["keep-alive"]
    assert_nil fields["proxy-connection"]
    assert_nil fields["upgrade"]
    assert_nil fields["connection"]
    assert_nil fields["te"]
    refute_predicate parser, :websocket?
    assert_predicate parser, :keep_alive?
  end

  def test_additional_malformed_request_lines_and_headers
    cases = {
      # Leading empty line before request line
      "\r\nGET / HTTP/1.1\r\nHost: a\r\n\r\n" => "HTTP1-REQUEST-LINE",
      # Extra spaces or tab in request line
      "GET  / HTTP/1.1\r\nHost: a\r\n\r\n" => "HTTP1-REQUEST-LINE",
      "GET /\tHTTP/1.1\r\nHost: a\r\n\r\n" => "HTTP1-REQUEST-LINE",
      # Missing version or wrong HTTP major/minor
      "GET /\r\nHost: a\r\n\r\n" => "HTTP1-REQUEST-LINE",
      "GET / HTTP/1.2\r\nHost: a\r\n\r\n" => "HTTP1-VERSION",
      "GET / HTTP/0.9\r\nHost: a\r\n\r\n" => "HTTP1-VERSION",
      # Non-token byte in method
      "G@T / HTTP/1.1\r\nHost: a\r\n\r\n" => "HTTP1-REQUEST-LINE",
      # Non-ASCII and DEL in target or header value
      "GET /a\x7fb HTTP/1.1\r\nHost: a\r\n\r\n" => "HTTP1-TARGET",
      "GET /a\x80b HTTP/1.1\r\nHost: a\r\n\r\n" => "HTTP1-TARGET",
      "GET / HTTP/1.1\r\nHost: a\r\nX-A: a\x7fb\r\n\r\n" => "HTTP1-FIELD-VALUE",
      "GET / HTTP/1.1\r\nHost: a\r\nX-A: a\x01b\r\n\r\n" => "HTTP1-FIELD-VALUE",
      # Missing colon or empty field name
      "GET / HTTP/1.1\r\nHost: a\r\nBrokenLine\r\n\r\n" => "HTTP1-FIELD-NAME",
      "GET / HTTP/1.1\r\nHost: a\r\n: value\r\n\r\n" => "HTTP1-FIELD-NAME",
      # HTTP/1.0 without Host on non-health path refused by RequestFields
      "GET / HTTP/1.0\r\n\r\n" => "REQUEST-HOST-MISSING",
      # WebSocket upgrade on HTTP/1.0 or with duplicate key or Transfer-Encoding
      "GET /ws HTTP/1.0\r\nHost: a\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: #{SAMPLE_KEY}\r\n\r\n" => "HTTP1-VERSION",
      "GET /ws HTTP/1.1\r\nHost: a\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: #{SAMPLE_KEY}\r\nSec-WebSocket-Key: #{SAMPLE_KEY}\r\n\r\n" => "HTTP1-WEBSOCKET-KEY",
      "GET /ws HTTP/1.1\r\nHost: a\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: #{SAMPLE_KEY}\r\nTransfer-Encoding: chunked\r\n\r\n" => "HTTP1-BODY",
      # Bare CR or bare LF inside header section
      "GET / HTTP/1.1\r\nHost: a\rX-B: 1\r\n\r\n" => "HTTP1-LINE-END",
      "GET / HTTP/1.1\r\nHost: a\nX-B: 1\r\n\r\n" => "HTTP1-LINE-END",
      # Transfer-Encoding empty or double chunked
      "POST / HTTP/1.1\r\nHost: a\r\nTransfer-Encoding: \r\n\r\n" => "HTTP1-TRANSFER-ENCODING",
      "POST / HTTP/1.1\r\nHost: a\r\nTransfer-Encoding: chunked, chunked\r\n\r\n" => "HTTP1-TRANSFER-ENCODING",
    }

    cases.each do |raw, rule|
      assert_rule(rule) { parse(raw) }
    end
  end
end
