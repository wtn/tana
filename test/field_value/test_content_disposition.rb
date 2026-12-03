require "test_helper"
require "tana/field_value/content_disposition"

class TestContentDisposition < Minitest::Test
  include TanaTest

  def setup
    @parser = Tana::FieldValue::ContentDisposition.new
  end

  def parse(value)
    @parser.parse(value)
    [@parser.name, @parser.filename]
  end

  # RFC 7578 4.2.
  def test_name
    assert_equal ["user", nil], parse("form-data; name=\"user\"")
    assert_equal ["", nil], parse("form-data; name=\"\"")
  end

  def test_filename
    assert_equal ["upload", "report.pdf"], parse("form-data; name=\"upload\"; filename=\"report.pdf\"")
    assert_equal ["upload", ""], parse("form-data; name=\"upload\"; filename=\"\"")
    assert_equal ["upload", "a.txt"], parse("form-data; filename=\"a.txt\"; name=\"upload\"")
  end

  def test_names_without_case_and_separators
    assert_equal ["a", "b"], parse("Form-Data;NAME=\"a\";\tFileName=\"b\"")
  end

  # The multipart/form-data encoding algorithm of WHATWG HTML escapes
  # LF, CR and the double quote, and no other byte.
  def test_escapes
    assert_equal ["a\"b", "x\r\ny.txt"], parse("form-data; name=\"a%22b\"; filename=\"x%0D%0Ay.txt\"")
    assert_equal ["100%", "%2", "%41%0a%0d"].join("|"), parse("form-data; name=\"100%|%2|%41%0a%0d\"")[0]
    assert_equal ["tags[]", "C:\\dir\\a b;c=d.txt"], parse("form-data; name=\"tags[]\"; filename=\"C:\\dir\\a b;c=d.txt\"")
  end

  # ruby-forms.txt: net/http writes \\ for a backslash. Chrome, curl
  # and Node write a backslash as it is, so Tana reads two backslashes.
  def test_backslash_is_a_byte_of_the_value
    assert_equal ["upload", "a\\\\b.txt"], parse("form-data; name=\"upload\"; filename=\"a\\\\b.txt\"")
    assert_equal ["upload", "dir\\"], parse("form-data; name=\"upload\"; filename=\"dir\\\"")
    assert_rule("CONTENT-DISPOSITION-SYNTAX") { @parser.parse("form-data; name=\"upload\"; filename=\"r \\\"final\\\" x.txt\"") }
  end

  def test_utf8
    name, filename = parse(binary("form-data; name=\"caf\xC3\xA9\"; filename=\"r\xC3\xA9sum\xC3\xA9.pdf\""))

    assert_equal "café", name
    assert_equal "résumé.pdf", filename
    assert_equal Encoding::UTF_8, name.encoding
    assert_equal Encoding::UTF_8, filename.encoding
    assert_rule("CONTENT-DISPOSITION-UTF8") { @parser.parse(binary("form-data; name=\"\xff\"")) }
    assert_rule("CONTENT-DISPOSITION-UTF8") { @parser.parse(binary("form-data; name=\"a\"; filename=\"\xC3\"")) }
  end

  def test_type
    ["attachment; name=\"a\"", "inline", "formdata; name=\"a\"", "form-data2; name=\"a\""].each do |value|
      assert_rule("CONTENT-DISPOSITION-TYPE") { @parser.parse(value) }
    end
  end

  def test_missing_name
    assert_rule("CONTENT-DISPOSITION-NAME") { @parser.parse("form-data") }
    assert_rule("CONTENT-DISPOSITION-NAME") { @parser.parse("form-data; filename=\"a\"") }
  end

  def test_repeated_parameter
    assert_rule("CONTENT-DISPOSITION-REPEATED") { @parser.parse("form-data; name=\"a\"; name=\"b\"") }
    assert_rule("CONTENT-DISPOSITION-REPEATED") { @parser.parse("form-data; name=\"a\"; filename=\"b\"; FILENAME=\"c\"") }
  end

  # RFC 7578 4.2: filename* must not be used.
  def test_other_parameter
    assert_rule("CONTENT-DISPOSITION-PARAMETER") { @parser.parse("form-data; name=\"a\"; size=\"1\"") }
    assert_rule("CONTENT-DISPOSITION-SYNTAX") { @parser.parse("form-data; name=\"a\"; filename*=UTF-8''a.txt") }
    assert_rule("CONTENT-DISPOSITION-PARAMETER") { @parser.parse("form-data; name=\"a\"; filename*=\"UTF-8''a.txt\"") }
  end

  def test_syntax
    [
      "", " form-data; name=\"a\"", "form-data ; name=\"a\"", "form-data; name=a", "form-data; name= \"a\"", "form-data; name =\"a\"",
      "form-data; name=\"a", "form-data; name=\"a\" ", "form-data; name=\"a\";", "form-data;; name=\"a\"", "form-data, name=\"a\"",
      "form-data; name=\"a\"x", "form-data; name=\"a\\\"b\"", "form-data; name=\"a\u0000\"", "form-data; name=\"a\nb\"", "form-data; =\"a\"",
      "form-data; name",
    ].each do |value|
      assert_rule("CONTENT-DISPOSITION-SYNTAX") { @parser.parse(value) }
    end
  end

  def test_length_limit
    value = "form-data; name=\"#{"a" * 1006}\""

    assert_equal 1024, value.bytesize
    assert_equal "a" * 1006, parse(value)[0]
    assert_rule("CONTENT-DISPOSITION-LENGTH") { @parser.parse("form-data; name=\"#{"a" * 1007}\"") }
  end

  def test_state_after_an_error
    @parser.parse("form-data; name=\"a\"; filename=\"b\"")
    assert_rule("CONTENT-DISPOSITION-SYNTAX") { @parser.parse("form-data; name=\"c\"; filename=\"d") }

    assert_equal "", @parser.name
    assert_nil @parser.filename
  end

  def test_reuse
    @parser.parse("form-data; name=\"a\"; filename=\"b\"")

    assert_equal ["c", nil], parse("form-data; name=\"c\"")
  end

  def test_loads_the_parser_and_the_error
    loaded = IO.popen([RbConfig.ruby, "-I", File.expand_path("../../lib", __dir__), "-e", <<~RUBY], &:read)
      before = $LOADED_FEATURES.dup
      require "tana/field_value/content_disposition"
      puts ($LOADED_FEATURES - before).map { |path| File.basename(path) }.sort
    RUBY

    assert_equal ["content_disposition.rb", "error.rb"], loaded.split("\n")
  end
end
