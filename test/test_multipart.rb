require "test_helper"
require "tana/multipart"
require "tana/multipart/sink"

class TestMultipart < Minitest::Test
  include TanaTest

  # Records [name, filename, content_type, data] for each part.
  class Sink < Tana::Multipart::Sink
    attr_reader :parts, :open

    def initialize
      @parts = []
      @open = false
    end

    def part(name, filename, content_type)
      raise "part inside a part" if @open

      @open = true
      @parts << [name, filename, content_type, "".b]
    end

    def data(bytes)
      raise "data outside a part" unless @open
      raise "empty data" if bytes.empty?

      @parts.last[3] << bytes
    end

    def part_end
      raise "part_end outside a part" unless @open

      @open = false
    end
  end

  BOUNDARY = "----WebKitFormBoundary7MA4YWxkTrZu0gW".freeze

  # The body that the multipart/form-data encoding algorithm of WHATWG
  # HTML writes for a text field, a file and an empty file input.
  BODY = [
    "------WebKitFormBoundary7MA4YWxkTrZu0gW",
    "Content-Disposition: form-data; name=\"title\"",
    "",
    "café au lait",
    "------WebKitFormBoundary7MA4YWxkTrZu0gW",
    "Content-Disposition: form-data; name=\"upload\"; filename=\"a%22b.bin\"",
    "Content-Type: application/octet-stream",
    "",
    "line 1\r\n--not the boundary\r\n\r\n------WebKitFormBoundary7MA4YWxkTrZu0g\u0000\xff",
    "------WebKitFormBoundary7MA4YWxkTrZu0gW",
    "Content-Disposition: form-data; name=\"empty\"; filename=\"\"",
    "Content-Type: application/octet-stream",
    "",
    "",
    "------WebKitFormBoundary7MA4YWxkTrZu0gW--",
    "",
  ].join("\r\n").b.freeze

  PARTS = [
    ["title", nil, nil, "café au lait".b],
    ["upload", "a\"b.bin", "application/octet-stream", "line 1\r\n--not the boundary\r\n\r\n------WebKitFormBoundary7MA4YWxkTrZu0g\u0000\xff".b],
    ["empty", "", "application/octet-stream", "".b],
  ].freeze

  def parse(body, boundary = BOUNDARY, chunk: nil)
    sink = Sink.new
    parser = Tana::Multipart.new(boundary, sink)
    if chunk.nil?
      parser.feed(body)
    else
      position = 0
      while position < body.bytesize
        parser.feed(body.byteslice(position, chunk))
        position += chunk
      end
    end
    parser.finish
    refute sink.open
    assert_equal sink.parts.length, parser.parts
    assert_predicate parser, :closed?
    sink.parts
  end

  def body(*lines)
    lines.join("\r\n").b
  end

  def test_whole_body
    assert_equal PARTS, parse(BODY)
  end

  def test_chunk_sizes
    [1, 2, 3, 5, 7, 16, 41, 42, 43, 100].each do |size|
      assert_equal PARTS, parse(BODY, chunk: size), "chunk size #{size}"
    end
  end

  def test_two_chunks_at_each_split
    (1...BODY.bytesize).each do |split|
      sink = Sink.new
      parser = Tana::Multipart.new(BOUNDARY, sink)
      parser.feed(BODY.byteslice(0, split))
      parser.feed(BODY.byteslice(split, BODY.bytesize - split))
      parser.finish

      assert_equal PARTS, sink.parts, "split at #{split}"
    end
  end

  def test_names_are_utf8
    parts = parse(body("--b", "Content-Disposition: form-data; name=\"caf\xC3\xA9\"", "", "x", "--b--", ""), "b")

    assert_equal "café", parts[0][0]
    assert_equal Encoding::UTF_8, parts[0][0].encoding
    assert_equal Encoding::BINARY, parts[0][3].encoding
  end

  # curl -F: a boundary of 24 hyphens and 16 hex digits, and no CRLF
  # needed after the closing delimiter.
  def test_closing_delimiter_without_crlf
    boundary = "------------------------d74496d66958873e"
    text = body("--#{boundary}", "Content-Disposition: form-data; name=\"a\"", "", "1", "--#{boundary}--")

    assert_equal [["a", nil, nil, "1"]], parse(text, boundary)
    assert_equal [["a", nil, nil, "1"]], parse(text, boundary, chunk: 1)
  end

  def test_no_parts
    assert_equal [], parse("--b--\r\n", "b")
    assert_equal [], parse("--b--", "b", chunk: 1)
  end

  def test_header_names_without_case_and_other_headers
    text = body("--b", "CONTENT-DISPOSITION:form-data; name=\"a\"", "content-type: \ttext/plain;charset=UTF-8 ", "X-Other: 1", "", "v", "--b--", "")

    assert_equal [["a", nil, "text/plain;charset=UTF-8", "v"]], parse(text, "b")
  end

  def test_repeated_names_are_separate_parts
    text = body("--b", "Content-Disposition: form-data; name=\"a\"", "", "1", "--b", "Content-Disposition: form-data; name=\"a\"", "", "2", "--b--", "")

    assert_equal [["a", nil, nil, "1"], ["a", nil, nil, "2"]], parse(text, "b")
  end

  def test_data_that_looks_like_the_delimiter
    data = "\r\n--b\r\r\n--bx\r\n-\r\n--".b
    text = body("--bb", "Content-Disposition: form-data; name=\"a\"", "", data, "--bb--", "")

    assert_equal [["a", nil, nil, data]], parse(text, "bb")
    assert_equal [["a", nil, nil, data]], parse(text, "bb", chunk: 1)
  end

  def fails(rule, text, boundary = "b")
    [nil, 1].each do |chunk|
      sink = Sink.new
      parser = Tana::Multipart.new(boundary, sink)
      assert_rule(rule) do
        if chunk.nil?
          parser.feed(text)
        else
          text.each_char { |char| parser.feed(char) }
        end
        parser.finish
      end
      refute_predicate parser, :closed?
      assert_rule("MULTIPART-STATE") { parser.feed("x") }
      assert_rule("MULTIPART-STATE") { parser.finish }
    end
  end

  def test_preamble
    fails("MULTIPART-PREAMBLE", "\r\n--b--\r\n")
    fails("MULTIPART-PREAMBLE", "preamble\r\n--b--\r\n")
    fails("MULTIPART-PREAMBLE", "--c--\r\n")
    fails("MULTIPART-PREAMBLE", "-- b--\r\n")
  end

  def test_bytes_after_the_boundary
    fails("MULTIPART-BOUNDARY", "--b \r\nContent-Disposition: form-data; name=\"a\"\r\n\r\n1\r\n--b--\r\n")
    fails("MULTIPART-BOUNDARY", "--b\nContent-Disposition: form-data; name=\"a\"\n\n1\n--b--\n")
    fails("MULTIPART-BOUNDARY", "--bx--\r\n")
    fails("MULTIPART-BOUNDARY", body("--b", "Content-Disposition: form-data; name=\"a\"", "", "1", "--b-", ""))
  end

  def test_epilogue
    fails("MULTIPART-EPILOGUE", "--b--\r\nepilogue")
    fails("MULTIPART-EPILOGUE", "--b--\r\n\r\n")
    fails("MULTIPART-EPILOGUE", "--b--\n")
    fails("MULTIPART-EPILOGUE", "--b-- \r\n")
    fails("MULTIPART-EPILOGUE", "--b--\r\n--b--\r\n")
  end

  def test_truncated
    fails("MULTIPART-TRUNCATED", "")
    fails("MULTIPART-TRUNCATED", "--b")
    fails("MULTIPART-TRUNCATED", "--b\r\n")
    fails("MULTIPART-TRUNCATED", "--b\r\nContent-Disposition: form-data; name=\"a\"\r\n")
    fails("MULTIPART-TRUNCATED", "--b\r\nContent-Disposition: form-data; name=\"a\"\r\n\r\n")
    fails("MULTIPART-TRUNCATED", "--b\r\nContent-Disposition: form-data; name=\"a\"\r\n\r\n1\r\n--b")
    fails("MULTIPART-TRUNCATED", "--b\r\nContent-Disposition: form-data; name=\"a\"\r\n\r\n1\r\n--b-")
    fails("MULTIPART-TRUNCATED", "--b--\r")
  end

  # RFC 2046 lets a part have headers and no blank line. The encoding
  # algorithm of WHATWG HTML writes the blank line.
  def test_part_with_no_blank_line
    fails("MULTIPART-DISPOSITION", "--b\r\n\r\n--b--\r\n")
    fails("MULTIPART-HEADER", "--b\r\nContent-Disposition: form-data; name=\"a\"\r\n--b--\r\n")
  end

  def test_part_headers
    fails("MULTIPART-DISPOSITION", body("--b", "Content-Type: text/plain", "", "1", "--b--", ""))
    fails("MULTIPART-DISPOSITION", body("--b", "", "1", "--b--", ""))
    fails("MULTIPART-HEADER-FOLD", body("--b", "Content-Disposition: form-data; name=\"a\"", " ; filename=\"b\"", "", "1", "--b--", ""))
    fails("MULTIPART-HEADER-FOLD", body("--b", "\tContent-Disposition: form-data; name=\"a\"", "", "1", "--b--", ""))
    fails("MULTIPART-HEADER", body("--b", "Content-Disposition form-data; name=\"a\"", "", "1", "--b--", ""))
    fails("MULTIPART-HEADER", body("--b", "Content-Disposition : form-data; name=\"a\"", "", "1", "--b--", ""))
    fails("MULTIPART-HEADER", body("--b", ": x", "", "1", "--b--", ""))
    fails("MULTIPART-HEADER", "--b\r\nContent-Disposition: form-data; name=\"a\"\nX: 1\r\n\r\n1\r\n--b--\r\n")
    fails("MULTIPART-HEADER", "--b\r\nContent-Disposition: form-data; name=\"a\"\r\nX: a\u0000b\r\n\r\n1\r\n--b--\r\n")
    fails("MULTIPART-HEADER-REPEATED", body("--b", "Content-Disposition: form-data; name=\"a\"", "content-disposition: form-data; name=\"b\"", "", "1", "--b--", ""))
    fails("MULTIPART-HEADER-REPEATED", body("--b", "Content-Disposition: form-data; name=\"a\"", "Content-Type: a/b", "Content-Type: a/b", "", "1", "--b--", ""))
    fails("MULTIPART-TRANSFER-ENCODING", body("--b", "Content-Disposition: form-data; name=\"a\"", "Content-Transfer-Encoding: base64", "", "MQ==", "--b--", ""))
  end

  def test_errors_of_the_field_value_parsers
    fails("CONTENT-DISPOSITION-TYPE", body("--b", "Content-Disposition: attachment; name=\"a\"", "", "1", "--b--", ""))
    fails("CONTENT-DISPOSITION-NAME", body("--b", "Content-Disposition: form-data", "", "1", "--b--", ""))
    fails("CONTENT-DISPOSITION-UTF8", body("--b", "Content-Disposition: form-data; name=\"\xff\"", "", "1", "--b--", ""))
    fails("CONTENT-TYPE-SYNTAX", body("--b", "Content-Disposition: form-data; name=\"a\"", "Content-Type: text", "", "1", "--b--", ""))
  end

  def test_header_size_limit
    disposition = "Content-Disposition: form-data; name=\"a\""
    room = Tana::Multipart::MAX_HEADER_BYTES - (disposition.bytesize + 2) - ("X-Filler: ".bytesize + 2) - 2

    assert_equal [["a", nil, nil, "1"]], parse(body("--b", disposition, "X-Filler: #{"x" * room}", "", "1", "--b--", ""), "b")
    fails("MULTIPART-HEADERS", body("--b", disposition, "X-Filler: #{"x" * (room + 1)}", "", "1", "--b--", ""))
    fails("MULTIPART-HEADERS", "--b\r\n#{"x" * 5000}")
  end

  def test_part_limit
    part = "--b\r\nContent-Disposition: form-data; name=\"a\"\r\n\r\n1\r\n"

    assert_equal Tana::Multipart::MAX_PARTS, parse("#{part * Tana::Multipart::MAX_PARTS}--b--\r\n", "b").length
    fails("MULTIPART-PARTS", "#{part * (Tana::Multipart::MAX_PARTS + 1)}--b--\r\n")
  end

  # RFC 2046 5.1.1.
  def test_boundary_parameter
    ["a", "a" * 70, "a b", "'()+_,-./:=?", "----WebKitFormBoundary7MA4YWxkTrZu0gW"].each do |boundary|
      assert_equal [], parse("--#{boundary}--\r\n", boundary)
    end
    ["", "a" * 71, "a ", "a\"b", "a;b", "a\r\nb", "é", "a*b", "a\u0000"].each do |boundary|
      assert_rule("MULTIPART-BOUNDARY-PARAMETER") { Tana::Multipart.new(boundary, Sink.new) }
    end
  end

  def test_feed_does_not_keep_the_chunk
    sink = Sink.new
    parser = Tana::Multipart.new(BOUNDARY, sink)
    chunk = BODY.dup
    parser.feed(chunk)
    chunk.clear
    parser.finish

    assert_equal PARTS, sink.parts
  end

  def test_loads_the_parser_and_the_field_values
    loaded = IO.popen([RbConfig.ruby, "-I", File.expand_path("../lib", __dir__), "-e", <<~RUBY], &:read)
      before = $LOADED_FEATURES.dup
      require "tana/multipart"
      puts ($LOADED_FEATURES - before).map { |path| File.basename(path) }.sort
    RUBY

    assert_equal ["content_disposition.rb", "content_type.rb", "error.rb", "multipart.rb", "sink.rb"], loaded.split("\n")
  end
end
