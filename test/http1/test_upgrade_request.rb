require "test_helper"
require "tana/fields"
require "tana/http1/upgrade_request"
require "tana/http2/request_fields"

class TestUpgradeRequest < Minitest::Test
  include TanaTest

  KEY = "dGhlIHNhbXBsZSBub25jZQ==".freeze
  LINES = ["GET /cable?a=1 HTTP/1.1", "Host: example.test:8080", "Upgrade: websocket", "Connection: Upgrade", "Sec-WebSocket-Key: #{KEY}",
           "Sec-WebSocket-Version: 13"].freeze

  def head(lines)
    "#{lines.join("\r\n")}\r\n\r\n".b
  end

  def parse(text, scheme = "http")
    request = Tana::HTTP1::UpgradeRequest.new
    request.parse(text, text.bytesize, scheme)
    request
  end

  def pairs(request)
    fields = Tana::Fields.new(request.block)
    Array.new(fields.count) { |i| [fields.name(i), fields.value(i)] }
  end

  # RFC 6455 section 1.3, the sample of the opening handshake, as nginx
  # and a browser send it.
  def test_upgrade_request_becomes_an_extended_connect
    request = parse(head(LINES + ["Sec-WebSocket-Protocol: chat, superchat", "Origin: http://example.test", "Cookie: a=1", "X-Forwarded-For:  192.0.2.1 \t"]), "https")

    assert_equal KEY, request.key
    assert_equal [[":method", "CONNECT"], [":scheme", "https"], [":authority", "example.test:8080"], [":path", "/cable?a=1"], [":protocol", "websocket"],
                  ["sec-websocket-version", "13"], ["sec-websocket-protocol", "chat, superchat"], ["origin", "http://example.test"], ["cookie", "a=1"],
                  ["x-forwarded-for", "192.0.2.1"]], pairs(request)
    assert_equal(-1, Tana::HTTP2::RequestFields.check(Tana::Fields.new(request.block)))
  end

  def test_field_values_without_case_and_as_lists
    lines = ["GET / HTTP/1.1", "HOST: h", "upgrade: WebSocket", "CONNECTION: keep-alive, Upgrade", "sec-websocket-key: #{KEY}"]

    assert_equal [[":method", "CONNECT"], [":scheme", "http"], [":authority", "h"], [":path", "/"], [":protocol", "websocket"]], pairs(parse(head(lines)))
  end

  def test_hop_fields_are_stripped
    assert_equal pairs(parse(head(LINES))), pairs(parse(head(LINES + ["Keep-Alive: timeout=5", "Proxy-Connection: close", "TE: gzip"])))
  end

  class CountedBuffer < String
    attr_reader :reads

    def byteindex(needle, offset = 0)
      @reads = (@reads || 0) + bytesize - offset
      super
    end
  end

  def test_incremental_scan
    text = head(LINES + ["X-Test: " + "a" * 4096])
    buffer = CountedBuffer.new
    length = 0
    text.each_byte do |byte|
      buffer << byte
      length = Tana::HTTP1::UpgradeRequest.size(buffer, buffer.bytesize - 1)
      break if length > 0
    end
    assert_equal text.bytesize, length
    assert_operator buffer.reads, :<, text.bytesize * 5
  end

  def test_size
    text = head(LINES)

    assert_equal text.bytesize, Tana::HTTP1::UpgradeRequest.size(text)
    assert_equal text.bytesize, Tana::HTTP1::UpgradeRequest.size(text + "frame bytes")
    assert_equal 0, Tana::HTTP1::UpgradeRequest.size(text.byteslice(0, text.bytesize - 1))
    assert_equal 0, Tana::HTTP1::UpgradeRequest.size("")
    assert_rule("HTTP1-HEAD-LENGTH") { Tana::HTTP1::UpgradeRequest.size("GET / HTTP/1.1\r\nx: #{"a" * 17_000}") }
  end

  def replace(index, line)
    lines = LINES.dup
    line.nil? ? lines.delete_at(index) : lines[index] = line
    head(lines)
  end

  def test_request_line
    {
      "POST / HTTP/1.1" => "HTTP1-METHOD", "get / HTTP/1.1" => "HTTP1-METHOD", "CONNECT example.test:80 HTTP/1.1" => "HTTP1-METHOD",
      "GET / HTTP/1.0" => "HTTP1-VERSION", "GET / HTTP/2" => "HTTP1-VERSION", "GET / http/1.1" => "HTTP1-VERSION",
      "GET /" => "HTTP1-REQUEST-LINE", "GET" => "HTTP1-REQUEST-LINE", "GET / a HTTP/1.1" => "HTTP1-TARGET", "GET  / HTTP/1.1" => "HTTP1-TARGET",
      "GET http://example.test/ HTTP/1.1" => "HTTP1-TARGET", "GET * HTTP/1.1" => "HTTP1-TARGET", "GET /a\tb HTTP/1.1" => "HTTP1-TARGET",
      "GET /caf\xC3\xA9 HTTP/1.1" => "HTTP1-TARGET", "" => "HTTP1-REQUEST-LINE",
    }.each do |line, rule|
      assert_rule(rule) { parse(replace(0, line)) }
    end
  end

  def test_field_lines
    {
      "Host : h" => "HTTP1-FIELD-NAME", ": h" => "HTTP1-FIELD-NAME", "Host" => "HTTP1-FIELD-NAME", " folded" => "HTTP1-FIELD-NAME",
      "\tfolded" => "HTTP1-FIELD-NAME", "Ho st: h" => "HTTP1-FIELD-NAME", "H\xC3\xB6st: h" => "HTTP1-FIELD-NAME", "X: a\x00b" => "HTTP1-FIELD-VALUE",
      "X: a\x7fb" => "HTTP1-FIELD-VALUE", "X: a\rb" => "HTTP1-LINE-END", "X: a\nb" => "HTTP1-LINE-END",
    }.each do |line, rule|
      assert_rule(rule) { parse(head(LINES + [line])) }
    end
    assert_rule("HTTP1-LINE-END") { parse("GET / HTTP/1.1\nHost: h\n\n".b) }
    assert_rule("HTTP1-FIELDS") { parse(head(LINES + Array.new(100) { |i| "x-#{i}: 1" })) }
    assert_rule("HTTP1-HEAD-LENGTH") { parse(head(LINES + ["x: #{"a" * 17_000}"])) }
  end

  # A request with a body is refused: the listener reads no body.
  def test_body_fields
    assert_rule("HTTP1-BODY") { parse(head(LINES + ["Content-Length: 0"])) }
    assert_rule("HTTP1-BODY") { parse(head(LINES + ["Transfer-Encoding: chunked"])) }
  end

  def test_host
    assert_rule("HTTP1-HOST") { parse(replace(1, nil)) }
    assert_rule("HTTP1-HOST") { parse(replace(1, "Host:")) }
    assert_rule("HTTP1-HOST") { parse(head(LINES + ["Host: other"])) }
  end

  # A plain GET, and a request with one of the two fields.
  def test_requests_that_are_no_upgrade
    assert_rule("HTTP1-UPGRADE") { parse(head(["GET / HTTP/1.1", "Host: h"])) }
    assert_rule("HTTP1-UPGRADE") { parse(replace(2, nil)) }
    assert_rule("HTTP1-UPGRADE") { parse(replace(3, nil)) }
    assert_rule("HTTP1-UPGRADE") { parse(replace(2, "Upgrade: h2c")) }
    assert_rule("HTTP1-UPGRADE") { parse(replace(3, "Connection: keep-alive")) }
    assert_rule("HTTP1-UPGRADE") { parse(replace(3, "Connection: upgraded")) }
  end

  def test_key
    assert_rule("HTTP1-WEBSOCKET-KEY") { parse(replace(4, nil)) }
    assert_rule("HTTP1-WEBSOCKET-KEY") { parse(replace(4, "Sec-WebSocket-Key: short")) }
    assert_rule("HTTP1-WEBSOCKET-KEY") { parse(replace(4, "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ=!")) }
    assert_rule("HTTP1-WEBSOCKET-KEY") { parse(replace(4, "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25j*Q==")) }
    assert_rule("HTTP1-WEBSOCKET-KEY") { parse(head(LINES + ["Sec-WebSocket-Key: #{KEY}"])) }
  end

  # The request field rules of Tana apply to the converted fields.
  def test_converted_fields_go_through_the_request_field_rules
    request = parse(head(LINES + ["x_under: 1"]))

    assert_rule("REQUEST-FIELD-UNDERSCORE") { Tana::HTTP2::RequestFields.check(Tana::Fields.new(request.block)) }
    request = parse(replace(1, "Host: user@example.test"))

    assert_raises(Tana::Error) { Tana::HTTP2::RequestFields.check(Tana::Fields.new(request.block)) }
  end
end
