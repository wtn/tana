require "test_helper"
require "tana/testing/transport"

class TestRequest < Minitest::Test
  include TanaTest

  def request(method, target, fields = [], chunks = [])
    @transport = Tana::Testing::Transport.new(chunks)
    Tana::Testing.request(@transport, method, target, fields)
  end

  def test_method_scheme_authority_and_target
    request = request("GET", "/a/b?c=1&d=%20", [["accept", "*/*"]])

    assert_equal "GET", request.request_method
    assert_equal "http", request.scheme
    assert_equal "localhost", request.authority
    assert_equal "/a/b?c=1&d=%20", request.target
    assert_equal "/a/b", request.path
    assert_equal "c=1&d=%20", request.query
    assert_equal "*/*", request["accept"]
    assert_nil request["x-absent"]
    assert_nil request.protocol
    assert_same request.path, request.path
  end

  def pairs(query)
    Array.new(query.count) { |i| [query.name(i), query.value(i)] }
  end

  class Files < Tana::Multipart::Sink
    attr_reader :parts

    def initialize
      @parts = []
    end

    def part(name, filename, content_type)
      @parts << [name, filename, content_type, "".b]
    end

    def data(bytes)
      @parts.last[3] << bytes
    end
  end

  def test_query_params
    request = request("GET", "/search?q=caf%C3%A9+au+lait&tags%5B%5D=a%26b&pct=100%")

    assert_equal [["q", "café au lait"], ["tags[]", "a&b"], ["pct", "100%"]], pairs(request.query_params)
    assert_equal "café au lait", request.query_params["q"]
    assert_same request.query_params, request.query_params
    assert_equal 0, request("GET", "/search").query_params.count
    assert_rule("QUERY-UTF8") { request("GET", "/search?q=%FF").query_params }
  end

  def test_cookies
    request = request("GET", "/", [["cookie", "sid=31d4d96e; theme=\"dark\""], ["cookie", "nameless"]])

    assert_equal "31d4d96e", request.cookies["sid"]
    assert_equal "\"dark\"", request.cookies["theme"]
    assert_equal 2, request.cookies.count
    assert_equal 1, request.cookies_skipped
    assert_same request.cookies, request.cookies
  end

  def test_cookies_of_a_request_with_no_cookie_field
    request = request("GET", "/")

    assert_equal 0, request.cookies_skipped
    assert_equal 0, request.cookies.count
    assert_nil request.cookies["sid"]
    assert_equal 0, request.cookies_skipped
  end

  def test_content_type
    request = request("POST", "/", [["content-type", "Text/Plain; charset=utf-8"]])

    assert_equal "text/plain", request.content_type.essence
    assert_predicate request.content_type, :utf8?
    assert_same request.content_type, request.content_type
    assert_nil request("POST", "/").content_type
    assert_rule("CONTENT-TYPE-SYNTAX") { request("POST", "/", [["content-type", "text"]]).content_type }
  end

  def test_urlencoded_form
    request = request("POST", "/", [["content-type", "application/x-www-form-urlencoded;charset=UTF-8"]], ["q=caf%C3%A9+au", "+lait&tags%5B%5D=a%26b"])

    assert_equal [["q", "café au lait"], ["tags[]", "a&b"]], pairs(request.form)
    assert_same request.form, request.form
    assert_predicate request.body, :ended?
  end

  def test_multipart_form
    body = "--b\r\nContent-Disposition: form-data; name=\"title\"\r\n\r\ncafé\r\n" \
      "--b\r\nContent-Disposition: form-data; name=\"upload\"; filename=\"a.txt\"\r\nContent-Type: text/plain\r\n\r\nfile data\r\n" \
      "--b\r\nContent-Disposition: form-data; name=\"empty\"; filename=\"\"\r\nContent-Type: application/octet-stream\r\n\r\n\r\n" \
      "--b\r\nContent-Disposition: form-data; name=\"n\"\r\n\r\n1\r\n--b--\r\n"
    chunks = body.b.scan(/.{1,11}/m)
    files = Files.new
    form = request("POST", "/", [["content-type", "multipart/form-data; boundary=b"]], chunks).form(files)

    assert_equal [["title", "café"], ["n", "1"]], pairs(form)
    assert_equal [["upload", "a.txt", "text/plain", "file data"]], files.parts
    assert_rule("MULTIPART-FILE") { request("POST", "/", [["content-type", "multipart/form-data; boundary=b"]], chunks).form }
  end

  def test_form_of_another_content_type
    assert_equal 0, request("POST", "/", [["content-type", "application/json"]], ["{}"]).form.count
    assert_equal 0, request("GET", "/").form.count
    request = request("POST", "/", [["content-type", "application/json"]], ["{}"])
    request.form

    assert_equal "{}", request.body.read_all
  end

  def test_form_repeats_decode_error
    req = request("POST", "/", [["content-type", "application/x-www-form-urlencoded"]], ["a=%FF"])
    2.times { assert_rule("QUERY-UTF8") { req.form } }
  end

  def test_form_errors
    form = "application/x-www-form-urlencoded"

    assert_rule("REQUEST-CHARSET") { request("POST", "/", [["content-type", "#{form};charset=iso-8859-1"]], ["a=1"]).form }
    assert_rule("REQUEST-CHARSET") { request("POST", "/", [["content-type", "multipart/form-data; boundary=b; charset=latin1"]], ["--b--"]).form }
    assert_rule("QUERY-UTF8") { request("POST", "/", [["content-type", form]], ["a=%FF"]).form }
    assert_rule("QUERY-FORM-LENGTH") { request("POST", "/", [["content-type", form]], ["a=12345"]).form(nil, 6) }
    assert_rule("MULTIPART-BOUNDARY-PARAMETER") { request("POST", "/", [["content-type", "multipart/form-data"]], ["--b--"]).form }
    assert_rule("MULTIPART-TRUNCATED") { request("POST", "/", [["content-type", "multipart/form-data; boundary=b"]], ["--b\r\n"]).form }
    assert_rule("MULTIPART-FORM-LENGTH") do
      request("POST", "/", [["content-type", "multipart/form-data; boundary=b"]], ["--b\r\nContent-Disposition: form-data; name=\"a\"\r\n\r\n12345\r\n--b--"]).form(nil, 5)
    end
  end

  def test_target_without_a_query_and_with_an_empty_query
    assert_equal ["/a", ""], [request("GET", "/a").path, request("GET", "/a").query]
    assert_equal ["/a", ""], [request("GET", "/a?").path, request("GET", "/a?").query]
    assert_equal ["/", "a?b"], [request("GET", "/?a?b").path, request("GET", "/?a?b").query]
    assert_equal ["*", ""], [request("OPTIONS", "*").path, request("OPTIONS", "*").query]
  end

  def test_authority_from_host
    block = Tana::HTTP2::HPACK::Block.new
    [[":method", "GET"], [":scheme", "https"], [":path", "/"], ["host", "example.com:8443"]].each do |name, value|
      block.add_strings(name, value)
    end
    request = Tana::Request.new(Tana::Fields.new(block), Tana::Body.new(Tana::Testing::Transport.new, -1))

    assert_equal "example.com:8443", request.authority
    assert_equal "https", request.scheme
  end

  def test_extended_connect
    request = request("CONNECT", "/cable", [[":scheme", "https"], [":authority", "example.com"], [":protocol", "websocket"]])

    assert_equal "websocket", request.protocol
    assert_equal "example.com", request.authority
  end

  def test_body_in_chunks_with_a_known_length
    request = request("POST", "/upload", [["content-length", "11"]], ["hello ", "world"])
    body = request.body

    assert_equal 11, body.length
    refute body.ended?
    assert_nil request.trailers
    assert_equal "hello ", body.read
    assert_equal Encoding::BINARY, body.read.encoding
    assert_nil body.read
    assert body.ended?
    assert_nil body.read
  end

  def test_body_with_an_unknown_length_and_trailers
    request = request("POST", "/upload", [], ["a", "b", "c"])
    block = Tana::HTTP2::HPACK::Block.new
    block.add_strings("x-checksum", "abc")
    @transport.request_trailers = Tana::Fields.new(block)

    assert_equal(-1, request.body.length)
    assert_nil request.trailers
    assert_equal "abc", request.body.read_all
    assert_equal "abc", request.trailers["x-checksum"]
  end

  def test_each_and_an_empty_body
    chunks = []
    request("POST", "/", [], ["a", "bc"]).body.each { |chunk| chunks << chunk }

    assert_equal ["a", "bc"], chunks
    assert_equal "", request("GET", "/").body.read_all
  end

  def test_websocket_protocol_field_has_a_length_limit
    fields = Tana::Fields.new(Tana::HTTP2::HPACK::Block.new)
    fields.add("sec-websocket-protocol", "app, #{"t" * 8000}")
    assert_equal 2, Tana::Request.new(fields, Tana::Body.new(nil, 0)).websocket_protocols.length

    fields = Tana::Fields.new(Tana::HTTP2::HPACK::Block.new)
    fields.add("sec-websocket-protocol", "t" * 8193)
    error = assert_raises(Tana::Error) { Tana::Request.new(fields, Tana::Body.new(nil, 0)).websocket_protocols }
    assert_equal "WEBSOCKET-PROTOCOL", error.rule
  end

  def test_websocket_protocols_rejects_empty_header_value
    req = request("CONNECT", "/ws", [[":protocol", "websocket"], ["sec-websocket-protocol", ""]])
    assert_rule("WEBSOCKET-PROTOCOL") { req.websocket_protocols }
  end
end
