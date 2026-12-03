require "test_helper"
require "tana/field_value/accept"

class TestAccept < Minitest::Test
  include TanaTest

  # chrome-plain.txt: Chrome 158, the page request and the favicon
  # request.
  CHROME_PAGE = "text/html,application/xhtml+xml,application/xml;q=0.9,image/jxl,image/avif,image/webp,image/apng," \
    "*/*;q=0.8,application/signed-exchange;v=b3;q=0.7".freeze
  CHROME_IMAGE = "image/jxl,image/avif,image/webp,image/apng,image/svg+xml,image/*,*/*;q=0.8".freeze

  def setup
    @parser = Tana::FieldValue::Accept.new
  end

  def ranges(value)
    count = @parser.parse(value)
    assert_equal count, @parser.count
    Array.new(count) { |i| [@parser.range(i), @parser.quality(i)] }
  end

  # curl-plain.txt.
  def test_one_range
    assert_equal [["*/*", 1000]], ranges("*/*")
    assert_equal [["application/json", 1000]], ranges("application/json")
  end

  def test_chrome_page
    assert_equal(
      [
        ["text/html", 1000], ["application/xhtml+xml", 1000], ["application/xml", 900], ["image/jxl", 1000],
        ["image/avif", 1000], ["image/webp", 1000], ["image/apng", 1000], ["*/*", 800],
        ["application/signed-exchange", 700],
      ],
      ranges(CHROME_PAGE),
    )
    assert @parser.parameters?(8)
    refute @parser.parameters?(2)
    assert_equal 1000, @parser.quality_of("text/html")
    assert_equal 900, @parser.quality_of("application/xml")
    assert_equal 800, @parser.quality_of("application/json")
    assert_equal 800, @parser.quality_of("application/signed-exchange")
    assert_equal "text/html", @parser.best(["application/json", "text/html"])
  end

  def test_chrome_image
    @parser.parse(CHROME_IMAGE)

    assert_equal 1000, @parser.quality_of("image/png")
    assert_equal 1000, @parser.quality_of("image/svg+xml")
    assert_equal 800, @parser.quality_of("text/html")
    assert_equal "image/png", @parser.best(["text/html", "image/png", "image/webp"])
  end

  # RFC 9110 12.5.1.
  def test_rfc_examples
    assert_equal [["audio/*", 200], ["audio/basic", 1000]], ranges("audio/*; q=0.2, audio/basic")
    assert_equal [["text/plain", 500], ["text/html", 1000], ["text/x-dvi", 800], ["text/x-c", 1000]],
      ranges("text/plain; q=0.5, text/html, text/x-dvi; q=0.8, text/x-c")

    @parser.parse("text/*;q=0.3, text/plain;q=0.7, text/plain;format=flowed, text/plain;format=fixed;q=0.4, */*;q=0.5")

    assert_equal 700, @parser.quality_of("text/plain")
    assert_equal 300, @parser.quality_of("text/html")
    assert_equal 500, @parser.quality_of("image/jpeg")
  end

  def test_qvalues
    assert_equal [["a/b", 0], ["c/d", 0], ["e/f", 1], ["g/h", 1000], ["i/j", 1000], ["k/l", 500], ["m/n", 1000]],
      ranges("a/b;q=0, c/d;q=0.000, e/f;q=0.001, g/h;q=1, i/j;q=1.000, k/l;Q=0.5, m/n;q=1.")
  end

  def test_invalid_qvalues
    ["a/b;q=", "a/b;q=2", "a/b;q=1.001", "a/b;q=0.1234", "a/b;q=.5", "a/b;q=-1", "a/b;q=1.5",
     "a/b;q=\"0.5\"", "a/b;q=0.5;q=0.5", "a/b;q=01", "a/b;q=1e0"].each do |value|
      assert_rule("ACCEPT-QVALUE") { @parser.parse(value) }
    end
  end

  def test_q_before_another_parameter
    assert_equal [["text/plain", 400]], ranges("text/plain;q=0.4;format=fixed")
    assert @parser.parameters?(0)
  end

  def test_range_is_lowercase
    assert_equal [["text/html", 1000], ["image/*", 1000]], ranges("Text/HTML, IMAGE/*")
    assert_equal 1000, @parser.quality_of("text/html")
    assert_equal 1000, @parser.quality_of("image/png")
  end

  def test_whitespace
    assert_equal [["a/b", 500], ["c/d", 1000]], ranges(" a/b \t;\t q=0.5 ,\tc/d ")
  end

  def test_quality_of
    @parser.parse("text/html, text/*;q=0.5, image/png;q=0")

    assert_equal 1000, @parser.quality_of("text/html")
    assert_equal 500, @parser.quality_of("text/plain")
    assert_equal 0, @parser.quality_of("image/png")
    assert_equal 0, @parser.quality_of("application/json")
    assert_equal 0, @parser.quality_of("text")
    assert_equal 0, @parser.quality_of("texthtml/x")
    assert_equal 500, @parser.quality_of("text/htm")
    assert_equal 500, @parser.quality_of("text/html5")
  end

  def test_specific_range_wins_over_an_earlier_wildcard
    @parser.parse("*/*, text/html;q=0")

    assert_equal 0, @parser.quality_of("text/html")
    assert_equal 1000, @parser.quality_of("text/plain")
  end

  def test_best
    @parser.parse("application/json;q=0.9, text/html;q=0.9, */*;q=0.1")

    assert_equal "application/json", @parser.best(["application/json", "text/html"])
    assert_equal "text/html", @parser.best(["text/html", "application/json"])
    assert_equal "image/png", @parser.best(["image/png"])
    assert_nil @parser.best([])
    @parser.parse("text/html")

    assert_nil @parser.best(["application/json", "image/png"])
  end

  def test_empty_element
    ["", " ", ",", "a/b,", ",a/b", "a/b,,c/d", "a/b, ,c/d"].each do |value|
      assert_rule("ACCEPT-EMPTY-ELEMENT") { @parser.parse(value) }
    end
  end

  def test_syntax
    [
      "text", "text/", "/html", "*", "*/html", "text/*html", "te*t/html", "*/*/*", "text/html/x", "text /html",
      "text/html x", "a/b;q=0,5x", "text/html;", "text/html;q", "text/html;=1", "text/html;a=", "text/html;a =1", "text/html;a= 1",
      "text/html;a=1 b", "text/html;;q=1", "a/b; c/d", "téxt/html", "text/html\n",
    ].each do |value|
      assert_rule("ACCEPT-SYNTAX") { @parser.parse(value) }
    end
  end

  def test_quoted_parameter
    assert_equal [["a/b", 500]], ranges("a/b;x=\"1, 2;y\";q=0.5")
    assert_rule("ACCEPT-QUOTED-STRING") { @parser.parse("a/b;x=\"1") }
    assert_rule("ACCEPT-QUOTED-STRING") { @parser.parse("a/b;x=\"1\\\"\"") }
    assert_rule("ACCEPT-QUOTED-STRING") { @parser.parse("a/b;x=\"é\"") }
  end

  def test_element_limit
    assert_equal 32, @parser.parse((["a/b"] * 32).join(","))
    assert_rule("ACCEPT-ELEMENTS") { @parser.parse((["a/b"] * 33).join(",")) }
  end

  def test_length_limit
    value = "a/b;x=#{"y" * 1018}"

    assert_equal 1024, value.bytesize
    assert_equal 1, @parser.parse(value)
    assert_rule("ACCEPT-LENGTH") { @parser.parse("#{value}y") }
  end

  def test_state_after_an_error
    @parser.parse("text/html")
    assert_rule("ACCEPT-SYNTAX") { @parser.parse("text/html, x") }

    assert_equal 0, @parser.count
    assert_equal 0, @parser.quality_of("text/html")
    assert_raises(IndexError) { @parser.range(0) }
    assert_raises(IndexError) { @parser.quality(0) }
    assert_raises(IndexError) { @parser.parameters?(-1) }
  end

  def test_error_message
    error = assert_rule("ACCEPT-QVALUE") { @parser.parse("text/html;q=1.5") }

    assert_equal "Accept: expected a qvalue at byte 12", error.message
  end

  def test_loads_the_parser_and_the_error
    loaded = IO.popen([RbConfig.ruby, "-I", File.expand_path("../../lib", __dir__), "-e", <<~RUBY], &:read)
      before = $LOADED_FEATURES.dup
      require "tana/field_value/accept"
      puts ($LOADED_FEATURES - before).map { |path| File.basename(path) }.sort
    RUBY

    assert_equal ["accept.rb", "error.rb"], loaded.split("\n")
  end

  def test_quality_of_is_case_insensitive_on_media_type_argument
    @parser.parse("text/html;q=0.8")
    assert_equal 800, @parser.quality_of("Text/HTML"), "Accept#quality_of failed on uppercase media type argument"
  end
end
