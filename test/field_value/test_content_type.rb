require "test_helper"
require "tana/field_value/content_type"

class TestContentType < Minitest::Test
  include TanaTest

  def setup
    @parser = Tana::FieldValue::ContentType.new
  end

  def parameters(value)
    count = @parser.parse(value)
    assert_equal count, @parser.count
    Array.new(count) { |i| [@parser.parameter_name(i), @parser.parameter_value(i)] }
  end

  # curl-plain.txt, haproxy-plain.txt, nginx-plain.txt.
  def test_type_and_subtype
    assert_equal 0, @parser.parse("application/json")
    assert_equal "application", @parser.type
    assert_equal "json", @parser.subtype
    assert_equal "application/json", @parser.essence
    assert_nil @parser.charset
    assert_nil @parser.boundary
  end

  def test_essence_is_lowercase
    @parser.parse("Text/HTML;Charset=UTF-8")

    assert_equal "text", @parser.type
    assert_equal "html", @parser.subtype
    assert_equal "text/html", @parser.essence
    assert_equal "UTF-8", @parser.charset
    assert_equal "charset", @parser.parameter_name(0)
  end

  def test_token_characters
    @parser.parse("application/vnd.api+json")

    assert_equal "application/vnd.api+json", @parser.essence
    assert_equal 0, @parser.parse("a!#$%&'*+-.^_`|~1/b!#$%&'*+-.^_`|~2")
  end

  # The serializer of WHATWG MIME Sniffing 4.5 writes ";" with no
  # space, as a fetch with a String body does.
  def test_parameters
    assert_equal [["charset", "UTF-8"]], parameters("text/plain;charset=UTF-8")
    assert_equal [["charset", "utf-8"]], parameters("application/json; charset=utf-8")
    assert_equal [["charset", "utf-8"], ["profile", "x"]], parameters("application/json \t;\t charset=utf-8;profile=x")
  end

  # curl -F, and a form submit of Chrome.
  def test_boundary
    @parser.parse("multipart/form-data; boundary=------------------------d74496d66958873e")

    assert_equal "multipart/form-data", @parser.essence
    assert_equal "------------------------d74496d66958873e", @parser.boundary
    @parser.parse("multipart/form-data; boundary=----WebKitFormBoundary7MA4YWxkTrZu0gW")

    assert_equal "----WebKitFormBoundary7MA4YWxkTrZu0gW", @parser.boundary
  end

  def test_quoted_value
    assert_equal [["boundary", "a b:c"], ["charset", ""]], parameters("multipart/form-data; boundary=\"a b:c\";charset=\"\"")
    assert_equal "a b:c", @parser.parameter("boundary")
    assert_equal [["x", "a;b=c"]], parameters("text/plain; x=\"a;b=c\"")
  end

  def test_parameter_lookup
    @parser.parse("text/plain; Charset=utf-8; a=1")

    assert_equal "utf-8", @parser.parameter("charset")
    assert_equal "1", @parser.parameter("a")
    assert_nil @parser.parameter("b")
    assert_nil @parser.parameter("chars")
  end

  # WHATWG Encoding 4.2: the labels of UTF-8, matched without case.
  def test_utf8
    ["text/plain", "text/plain;charset=utf-8", "text/plain;charset=UTF-8", "text/plain; charset=\"utf8\"",
     "text/plain;charset=unicode-1-1-utf-8", "text/plain;charset=unicode11utf8", "text/plain;charset=unicode20utf8",
     "text/plain;charset=x-Unicode20UTF8", "multipart/form-data; boundary=x"].each do |value|
      @parser.parse(value)

      assert_predicate @parser, :utf8?, value
    end
    ["text/plain;charset=iso-8859-1", "text/plain;charset=utf-16", "text/plain;charset=utf-88", "text/plain;charset=utf",
     "text/plain;charset=\"\"", "text/plain;charset=\" utf-8\"", "text/plain;charset=us-ascii"].each do |value|
      @parser.parse(value)

      refute_predicate @parser, :utf8?, value
    end
  end

  def test_syntax
    [
      "", "text", "text/", "/html", "text/html/x", "text /html", "text/ html", " text/html", "text/html ,", "text/html, text/plain",
      "text/html x", "text/html ", "text/html;a=1 ", "text/html;a=1\t", "text/html;charset", "text/html;charset=", "text/html;=utf-8", "text/html;charset =utf-8",
      "text/html;charset= utf-8", "text/html;charset=utf-8 x", "text/html;charset=\"utf-8\"x", "text/html;charset=a,b",
      "text/html;charset=a b", "téxt/html", "text/html;charset=é", "text/html\n",
    ].each do |value|
      assert_rule("CONTENT-TYPE-SYNTAX") { @parser.parse(value) }
    end
  end

  def test_empty_parameter
    ["text/html;", "text/html; ", "text/html;;charset=utf-8", "text/html;charset=utf-8;", "text/html; ;a=1"].each do |value|
      assert_rule("CONTENT-TYPE-EMPTY-PARAMETER") { @parser.parse(value) }
    end
  end

  def test_repeated_parameter
    assert_rule("CONTENT-TYPE-REPEATED") { @parser.parse("text/html;charset=utf-8;charset=utf-8") }
    assert_rule("CONTENT-TYPE-REPEATED") { @parser.parse("multipart/form-data; boundary=a; x=1; BOUNDARY=b") }
    assert_equal 2, @parser.parse("text/html;a=1;ab=1")
  end

  def test_quoted_string
    assert_rule("CONTENT-TYPE-QUOTED-STRING") { @parser.parse("text/html;charset=\"utf-8") }
    assert_rule("CONTENT-TYPE-QUOTED-STRING") { @parser.parse("text/html;charset=\"") }
    assert_rule("CONTENT-TYPE-QUOTED-STRING") { @parser.parse("text/html;x=\"a\u0000b\"") }
    assert_rule("CONTENT-TYPE-QUOTED-STRING") { @parser.parse("text/html;x=\"a\u007fb\"") }
    assert_rule("CONTENT-TYPE-QUOTED-PAIR") { @parser.parse("text/html;x=\"a\\\"b\"") }
    assert_rule("CONTENT-TYPE-OBS-TEXT") { @parser.parse("text/html;x=\"é\"") }
    assert_equal [["x", "a\tb"]], parameters("text/html;x=\"a\tb\"")
  end

  def test_parameter_limit
    value = "text/html;#{Array.new(8) { |i| "p#{i}=#{i}" }.join(";")}"

    assert_equal 8, @parser.parse(value)
    assert_equal "7", @parser.parameter("p7")
    assert_rule("CONTENT-TYPE-PARAMETERS") { @parser.parse("#{value};p8=8") }
  end

  def test_length_limit
    value = "text/html;x=#{"a" * 244}"

    assert_equal 256, value.bytesize
    assert_equal 1, @parser.parse(value)
    assert_rule("CONTENT-TYPE-LENGTH") { @parser.parse("#{value}a") }
  end

  def test_state_after_an_error
    @parser.parse("text/html;charset=iso-8859-1")
    assert_rule("CONTENT-TYPE-SYNTAX") { @parser.parse("text/html;charset") }

    assert_equal 0, @parser.count
    assert_equal "", @parser.type
    assert_equal "", @parser.subtype
    assert_equal "", @parser.essence
    assert_nil @parser.charset
    assert_predicate @parser, :utf8?
    assert_raises(IndexError) { @parser.parameter_name(0) }
  end

  def test_reuse
    @parser.parse("multipart/form-data; boundary=abc; charset=utf-8")

    assert_equal [], parameters("application/json")
    assert_nil @parser.boundary
    assert_raises(IndexError) { @parser.parameter_value(0) }
    assert_raises(IndexError) { @parser.parameter_name(-1) }
  end

  def test_error_message
    error = assert_rule("CONTENT-TYPE-SYNTAX") { @parser.parse("text/html;charset") }

    assert_equal "Content-Type: expected a parameter name and \"=\" at byte 17", error.message
  end

  def test_loads_the_parser_and_the_error
    loaded = IO.popen([RbConfig.ruby, "-I", File.expand_path("../../lib", __dir__), "-e", <<~RUBY], &:read)
      before = $LOADED_FEATURES.dup
      require "tana/field_value/content_type"
      puts ($LOADED_FEATURES - before).map { |path| File.basename(path) }.sort
    RUBY

    assert_equal ["content_type.rb", "error.rb"], loaded.split("\n")
  end
end
