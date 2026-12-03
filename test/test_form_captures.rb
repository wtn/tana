require "support/captures_helper"
require "tana/cookie"
require "tana/field_value/accept"
require "tana/field_value/content_type"
require "tana/field_value/range"
require "tana/multipart"
require "tana/multipart/form"
require "tana/query"

# The forms captures (test/captures/data/*-forms.txt) through the app-data
# parsers. capture.rb writes the files; the boundaries differ by run.
class TestFormCaptures < Minitest::Test
  include CapturesTest

  PAIRS = [["q", "café au lait"], ["tags[]", "a&b"], ["pct", "100%"]].freeze
  FILE_NAME = "résumé \"final\" \\ x.txt".freeze

  # Records [name, filename, content_type, data] for each file part.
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

    def part_end
    end
  end

  def requests(name)
    @requests ||= {}
    @requests[name] ||= replay(name).requests.to_h { |request| [request.fields[":path"].split("?", 2)[0], request] }
  end

  def target_query(name, path)
    Tana::Query.parse(requests(name).fetch(path).fields[":path"].split("?", 2)[1])
  end

  def pairs(query)
    Array.new(query.count) { |i| [query.name(i), query.value(i)] }
  end

  def content_type(name, path)
    parser = Tana::FieldValue::ContentType.new
    parser.parse(requests(name).fetch(path).fields["content-type"])
    parser
  end

  def form_body(name, path)
    assert_equal "application/x-www-form-urlencoded", content_type(name, path).essence
    assert_predicate content_type(name, path), :utf8?
    pairs(Tana::Query.parse_form(requests(name).fetch(path).data))
  end

  # [text fields, file parts] of a multipart body.
  def multipart(name, path)
    type = content_type(name, path)
    assert_equal "multipart/form-data", type.essence
    files = Files.new
    form = Tana::Multipart::Form.new(files)
    body = requests(name).fetch(path).data
    [body.bytesize, 1, 13].each do |chunk|
      files.parts.clear
      form = Tana::Multipart::Form.new(files)
      parser = Tana::Multipart.new(type.boundary, form)
      position = 0
      while position < body.bytesize
        parser.feed(body.byteslice(position, chunk))
        position += chunk
      end
      parser.finish
    end
    [pairs(form), files.parts]
  end

  def cookie(name, path)
    parsed = Tana::Cookie.parse(requests(name).fetch(path).fields["cookie"])
    [Array.new(parsed.count) { |i| [parsed.name(i), parsed.value(i)] }, parsed.skipped]
  end

  def range(name, path)
    parser = Tana::FieldValue::Range.new
    kind = parser.parse(requests(name).fetch(path).fields["range"])
    [kind, parser.first, parser.last, parser.suffix]
  end

  def test_query_strings
    lines = ["lines", "one\r\ntwo"]

    assert_equal [*PAIRS, lines], pairs(target_query("chrome-forms", "/browser/form-get"))
    assert_equal PAIRS, pairs(target_query("curl-forms", "/curl/get"))
    assert_equal PAIRS, pairs(target_query("node-forms", "/node/get-params"))
    assert_equal PAIRS, pairs(target_query("python-forms", "/urllib/get"))
    assert_equal PAIRS, pairs(target_query("ruby-forms", "/ruby/get"))
  end

  # A "%" with no two hex digits after it is sent as written.
  def test_lone_percent_sign
    assert_equal "/browser/fetch-get?q=100%&x=caf%C3%A9%20au%20lait&y=%zz", requests("chrome-forms").fetch("/browser/fetch-get").fields[":path"]
    assert_equal [["q", "100%"], ["x", "café au lait"], ["y", "%zz"]], pairs(target_query("chrome-forms", "/browser/fetch-get"))
    assert_equal "/node/get?q=caf%C3%A9%20au%20lait&pct=100%&tags[]=a%20b", requests("node-forms").fetch("/node/get").fields[":path"]
    assert_equal [["q", "café au lait"], ["pct", "100%"], ["tags[]", "a b"]], pairs(target_query("node-forms", "/node/get"))
  end

  # curl sends the bytes of the URL it was given, with no escape.
  def test_curl_raw_bytes_in_the_target
    assert_equal binary("/curl/typed?q=100%&x=caf\xC3\xA9&y=%zz"), requests("curl-forms").fetch("/curl/typed").fields[":path"]
    assert_equal [["q", "100%"], ["x", "café"], ["y", "%zz"]], pairs(target_query("curl-forms", "/curl/typed"))
  end

  def test_form_bodies
    assert_equal [*PAIRS, ["lines", "one\r\ntwo"]], form_body("chrome-forms", "/browser/form-urlencoded")
    assert_equal PAIRS, form_body("chrome-forms", "/browser/fetch-urlencoded")
    assert_equal PAIRS, form_body("curl-forms", "/curl/urlencoded")
    assert_equal PAIRS, form_body("node-forms", "/node/urlencoded")
    assert_equal PAIRS, form_body("python-forms", "/urllib/urlencoded")
    assert_equal PAIRS, form_body("ruby-forms", "/ruby/urlencoded")
  end

  def test_content_types
    {
      ["chrome-forms", "/browser/form-urlencoded"] => "application/x-www-form-urlencoded",
      ["chrome-forms", "/browser/fetch-urlencoded"] => "application/x-www-form-urlencoded;charset=UTF-8",
      ["chrome-forms", "/browser/fetch-string"] => "text/plain;charset=UTF-8",
      ["chrome-forms", "/browser/xhr-string"] => "text/plain;charset=UTF-8",
      ["chrome-forms", "/browser/fetch-json"] => "application/json",
      ["chrome-forms", "/browser/fetch-blob"] => "text/plain; charset=utf-8",
      ["node-forms", "/node/urlencoded"] => "application/x-www-form-urlencoded;charset=UTF-8",
      ["node-forms", "/node/string"] => "text/plain;charset=UTF-8",
      ["curl-forms", "/curl/string"] => "application/x-www-form-urlencoded",
      ["python-forms", "/urllib/string"] => "application/x-www-form-urlencoded",
    }.each do |(name, path), value|
      assert_equal value, requests(name).fetch(path).fields["content-type"], path
      assert_predicate content_type(name, path), :utf8?, path
    end
    assert_nil requests("ruby-forms").fetch("/ruby/string").fields["content-type"]
  end

  def test_boundaries
    assert_match(/\A----WebKitFormBoundary[A-Za-z0-9]{16}\z/, content_type("chrome-forms", "/browser/form-multipart").boundary)
    assert_match(/\A-{24}[A-Za-z0-9]{22}\z/, content_type("curl-forms", "/curl/multipart").boundary)
    assert_match(/\A----formdata-undici-0\d{11}\z/, content_type("node-forms", "/node/multipart").boundary)
    assert_match(/\A[A-Za-z0-9_-]{54}\z/, content_type("ruby-forms", "/ruby/multipart").boundary)
  end

  def test_chrome_form_multipart
    fields, files = multipart("chrome-forms", "/browser/form-multipart")

    assert_equal [["title", "café au lait"], ["na\"me", "quote in the field name"], ["lines", "one\r\ntwo"]], fields
    assert_equal [["upload", FILE_NAME, "text/plain", "file data\n"]], files
    assert_includes requests("chrome-forms").fetch("/browser/form-multipart").data, binary("filename=\"r\xC3\xA9sum\xC3\xA9 %22final%22 \\ x.txt\"")
    assert_includes requests("chrome-forms").fetch("/browser/form-multipart").data, "name=\"na%22me\""
    assert_includes requests("chrome-forms").fetch("/browser/form-multipart").data, "name=\"empty\"; filename=\"\"\r\nContent-Type: application/octet-stream\r\n\r\n\r\n--"
  end

  # Chrome, curl and Node write %22 for a quote and leave a backslash.
  def test_multipart_of_fetch_curl_and_node
    [["chrome-forms", "/browser/fetch-multipart", "café au lait"], ["curl-forms", "/curl/multipart", "café au lait"],
     ["node-forms", "/node/multipart", "café"]].each do |name, path, title|
      fields, files = multipart(name, path)

      assert_equal [["title", title]], fields, path
      assert_equal [["upload", FILE_NAME, "text/plain", "file data\n"]], files, path
      assert requests(name).fetch(path).data.end_with?("--\r\n"), path
    end
  end

  # Ruby's net/http writes a backslash before a quote and before a
  # backslash in a file name. Tana reads a backslash as a byte of the
  # value, so the value ends at the first quote.
  def test_ruby_multipart_is_refused
    body = requests("ruby-forms").fetch("/ruby/multipart").data

    assert_includes body, binary("filename=\"r\xC3\xA9sum\xC3\xA9 \\\"final\\\" \\\\ x.txt\"")
    assert_rule("CONTENT-DISPOSITION-SYNTAX") { multipart("ruby-forms", "/ruby/multipart") }
  end

  # Chrome sends a cookie with no name as its value alone, and the
  # UTF-8 bytes of a non-ASCII value.
  def test_chrome_cookies
    value = requests("chrome-forms").fetch("/browser/fetch-get").fields["cookie"]

    assert_equal binary("plain=1; quoted=\"a b\"; utf8=caf\xC3\xA9; eq=a=b==; nameless-value; empty="), value
    assert_equal [[["plain", "1"], ["quoted", "\"a b\""], ["utf8", "café"], ["eq", "a=b=="], ["empty", ""]], 1],
      cookie("chrome-forms", "/browser/fetch-get")
  end

  def test_client_cookies
    [["curl-forms", "/curl/cookie"], ["node-forms", "/node/cookie"], ["python-forms", "/urllib/cookie"], ["ruby-forms", "/ruby/cookie"]].each do |name, path|
      assert_equal [[["sid", "31d4d96e"], ["theme", "\"dark\""]], 0], cookie(name, path), path
    end
  end

  def test_ranges
    bytes = Tana::FieldValue::Range::BYTES

    assert_equal "bytes=0-", requests("chrome-forms").fetch("/browser/video.mp4").fields["range"]
    assert_equal [bytes, 0, -1, -1], range("chrome-forms", "/browser/video.mp4")
    assert_equal [bytes, 0, 99, -1], range("chrome-forms", "/browser/fetch-range")
    assert_equal [bytes, 0, 99, -1], range("curl-forms", "/curl/range")
    assert_equal [bytes, -1, -1, 500], range("curl-forms", "/curl/range-suffix")
    assert_equal [bytes, 100, -1, -1], range("curl-forms", "/curl/range-resume")
    assert_equal [bytes, 0, 99, -1], range("node-forms", "/node/range")
    assert_equal [bytes, 0, 99, -1], range("ruby-forms", "/ruby/range")
    assert_equal "bytes=0-0,-1", requests("curl-forms").fetch("/curl/range-two").fields["range"]
    assert_equal [Tana::FieldValue::Range::IGNORED, -1, -1, -1], range("curl-forms", "/curl/range-two")
  end

  def test_accept_of_each_request
    parser = Tana::FieldValue::Accept.new
    seen = []
    %w[chrome-forms safari-forms firefox-forms curl-forms node-forms python-forms ruby-forms].each do |name|
      replay(name).requests.each do |request|
        value = request.fields["accept"]
        next if value.nil?

        seen << value
        assert_operator parser.parse(value), :>=, 1, value
      end
    end

    assert_includes seen, "*/*"
    assert_equal 800, parser.tap { |accept| accept.parse(seen.find { |value| value.start_with?("text/html,") }) }.quality_of("application/json")
  end
  # Safari 27.2 and Firefox 161 through HAProxy: the query strings,
  # the form bodies and the content types are those of Chrome.
  def test_safari_and_firefox_encode_as_chrome
    %w[safari-forms firefox-forms].each do |name|
      assert_equal [*PAIRS, ["lines", "one\r\ntwo"]], pairs(target_query(name, "/browser/form-get")), name
      assert_equal "/browser/fetch-get?q=100%&x=caf%C3%A9%20au%20lait&y=%zz", requests(name).fetch("/browser/fetch-get").fields[":path"], name
      assert_equal [*PAIRS, ["lines", "one\r\ntwo"]], form_body(name, "/browser/form-urlencoded"), name
      assert_equal PAIRS, form_body(name, "/browser/fetch-urlencoded"), name
      {
        "/browser/form-urlencoded" => "application/x-www-form-urlencoded", "/browser/fetch-urlencoded" => "application/x-www-form-urlencoded;charset=UTF-8",
        "/browser/fetch-string" => "text/plain;charset=UTF-8", "/browser/xhr-string" => "text/plain;charset=UTF-8",
        "/browser/fetch-json" => "application/json", "/browser/fetch-blob" => "text/plain; charset=utf-8",
      }.each do |path, value|
        assert_equal value, requests(name).fetch(path).fields["content-type"], "#{name} #{path}"
      end
    end
  end

  # The file name and the field name are written as Chrome writes
  # them: %22 for a quote, a backslash as it is, UTF-8 bytes.
  def test_safari_and_firefox_multipart
    %w[safari-forms firefox-forms].each do |name|
      fields, files = multipart(name, "/browser/form-multipart")

      assert_equal [["title", "café au lait"], ["na\"me", "quote in the field name"], ["lines", "one\r\ntwo"]], fields, name
      assert_equal [["upload", FILE_NAME, "text/plain", "file data\n"]], files, name
      data = requests(name).fetch("/browser/form-multipart").data

      assert_includes data, binary("filename=\"r\xC3\xA9sum\xC3\xA9 %22final%22 \\ x.txt\""), name
      assert_includes data, "name=\"na%22me\"", name
      assert_includes data, "name=\"empty\"; filename=\"\"\r\nContent-Type: application/octet-stream\r\n\r\n\r\n--", name
      fields, files = multipart(name, "/browser/fetch-multipart")

      assert_equal [["title", "café au lait"]], fields, name
      assert_equal [["upload", FILE_NAME, "text/plain", "file data\n"]], files, name
    end
    assert_match(/\A----WebKitFormBoundary[A-Za-z0-9]{16}\z/, content_type("safari-forms", "/browser/form-multipart").boundary)
    assert_match(/\A----geckoformboundary[0-9a-f]{32}\z/, content_type("firefox-forms", "/browser/form-multipart").boundary)
  end

  # The page sets six cookies, one of them as "nameless-value" with no
  # "=". Chrome sends the value alone, Firefox sends "nameless-value="
  # (a name with an empty value), and Safari does not send the cookie
  # and orders the others by name.
  def test_safari_and_firefox_cookies
    assert_equal binary("empty=; eq=a=b==; plain=1; quoted=\"a b\"; utf8=caf\xC3\xA9"), requests("safari-forms").fetch("/browser/fetch-get").fields["cookie"]
    assert_equal [[["empty", ""], ["eq", "a=b=="], ["plain", "1"], ["quoted", "\"a b\""], ["utf8", "café"]], 0], cookie("safari-forms", "/browser/fetch-get")
    assert_equal binary("plain=1; quoted=\"a b\"; utf8=caf\xC3\xA9; eq=a=b==; nameless-value=; empty="), requests("firefox-forms").fetch("/browser/fetch-get").fields["cookie"]
    assert_equal [[["plain", "1"], ["quoted", "\"a b\""], ["utf8", "café"], ["eq", "a=b=="], ["nameless-value", ""], ["empty", ""]], 0],
      cookie("firefox-forms", "/browser/fetch-get")
  end

  # A video element: Firefox asks for "bytes=0-" as Chrome does, and
  # Safari asks for the first two bytes and then for the whole file by
  # its last position.
  def test_safari_and_firefox_ranges
    bytes = Tana::FieldValue::Range::BYTES
    video = replay("safari-forms").requests.select { |request| request.fields[":path"] == "/browser/video.mp4" }.map { |request| request.fields["range"] }

    assert_equal ["bytes=0-1", "bytes=0-1445"], video
    assert_equal [bytes, 0, 1445, -1], range("safari-forms", "/browser/video.mp4")
    assert_equal [bytes, 0, -1, -1], range("firefox-forms", "/browser/video.mp4")
    assert_equal [bytes, 0, 99, -1], range("safari-forms", "/browser/fetch-range")
    assert_equal [bytes, 0, 99, -1], range("firefox-forms", "/browser/fetch-range")
  end

end
