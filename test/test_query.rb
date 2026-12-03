require "test_helper"
require "tana/query"

class TestQuery < Minitest::Test
  include TanaTest

  def pairs(input)
    query = Tana::Query.parse(input)
    Array.new(query.count) { |i| [query.name(i), query.value(i)] }
  end

  # WHATWG URL 5.1, the application/x-www-form-urlencoded parser.
  def test_percent_encoded_utf8
    assert_equal [["café", "é"]], pairs("caf%C3%A9=%C3%A9")
    assert_equal [["x", "éé"]], pairs("x=é%C3%A9")
  end

  def test_pairs
    assert_equal [], pairs("")
    assert_equal [["a", "1"]], pairs("a=1")
    assert_equal [["a", "1"], ["b", "2"]], pairs("a=1&b=2")
  end

  def test_empty_sequences_are_skipped
    assert_equal [["a", "1"]], pairs("&&a=1&&")
    assert_equal [], pairs("&")
  end

  def test_split_at_the_first_equals_sign
    assert_equal [["flag", ""]], pairs("flag")
    assert_equal [["a", ""]], pairs("a=")
    assert_equal [["", "v"]], pairs("=v")
    assert_equal [["", ""]], pairs("=")
    assert_equal [["a", "b=c"]], pairs("a=b=c")
  end

  def test_plus_is_a_space
    assert_equal [["q", "a b"], ["c d", "1"]], pairs("q=a+b&c+d=1")
    assert_equal [["q", "+"]], pairs("q=%2B")
  end

  def test_percent_decoding
    assert_equal [["q", "A+/ "]], pairs("q=%41%2b%2F%20")
    assert_equal [["q", "a&b"], ["a=b", "c"]], pairs("q=a%26b&a%3Db=c")
    assert_equal [["q", "été"]], pairs("q=%C3%A9t%C3%A9")
    assert_equal [["q", "\u0000"]], pairs("q=%00")
  end

  def test_percent_without_two_hex_digits_is_kept
    assert_equal [["q", "100%"]], pairs("q=100%")
    assert_equal [["q", "%4"]], pairs("q=%4")
    assert_equal [["q", "%zz1"]], pairs("q=%zz1")
    assert_equal [["%", "%"]], pairs("%=%")
  end

  def test_semicolon_is_not_a_separator
    assert_equal [["a", "1;b=2"]], pairs("a=1;b=2")
  end

  # UTF-8 decode without BOM keeps a byte order mark.
  def test_byte_order_mark_is_kept
    assert_equal [["q", "﻿x"]], pairs("q=%EF%BB%BFx")
  end

  def test_names_and_values_are_utf8
    query = Tana::Query.parse(binary("caf\xC3\xA9=%C3%A9&a=1"))

    assert_equal "café", query.name(0)
    assert_equal "é", query.value(0)
    [query.name(0), query.value(0), query.name(1), query.value(1)].each do |text|
      assert_equal Encoding::UTF_8, text.encoding
    end
  end

  def test_invalid_utf8
    ["q=%C3", "q=%C0%AF", "%FF=1", "q=%ED%A0%80", binary("q=\xff"), "a=1&b=%C3%28"].each do |input|
      assert_rule("QUERY-UTF8") { Tana::Query.parse(input) }
    end
  end

  def test_length_limit
    input = "a=#{"x" * (Tana::Query::MAX_LENGTH - 2)}"

    assert_equal Tana::Query::MAX_LENGTH, input.bytesize
    assert_equal 1, Tana::Query.parse(input).count
    assert_rule("QUERY-LENGTH") { Tana::Query.parse("#{input}x") }
  end

  def test_pair_limit
    input = (["a=1"] * Tana::Query::MAX_PAIRS).join("&")

    assert_equal Tana::Query::MAX_PAIRS, Tana::Query.parse(input).count
    assert_equal Tana::Query::MAX_PAIRS, Tana::Query.parse("&#{input}&&").count
    assert_rule("QUERY-PAIRS") { Tana::Query.parse("#{input}&a") }
  end

  def test_form_body_limits
    input = "a=#{"x" * 20_000}"

    assert_rule("QUERY-LENGTH") { Tana::Query.parse(input) }
    assert_equal 1, Tana::Query.parse_form(input).count
    assert_equal 1, Tana::Query.parse_form(input, 20_002).count
    assert_rule("QUERY-FORM-LENGTH") { Tana::Query.parse_form(input, 20_001) }
    assert_rule("QUERY-FORM-LENGTH") { Tana::Query.parse_form("a" * (Tana::Query::FORM_MAX_LENGTH + 1)) }
  end

  def test_form_body_pair_limit
    input = (["a=1"] * Tana::Query::FORM_MAX_PAIRS).join("&")

    assert_rule("QUERY-PAIRS") { Tana::Query.parse(input) }
    assert_equal Tana::Query::FORM_MAX_PAIRS, Tana::Query.parse_form(input).count
    assert_rule("QUERY-FORM-PAIRS") { Tana::Query.parse_form("#{input}&a") }
  end

  def test_form_body
    query = Tana::Query.parse_form("q=caf%C3%A9+au+lait&tags%5B%5D=a%26b&pct=100%25")

    assert_equal "café au lait", query["q"]
    assert_equal "a&b", query["tags[]"]
    error = assert_rule("QUERY-UTF8") { Tana::Query.parse_form("a=%FF") }
    assert_equal "form body: the pair at byte 0 is not UTF-8 after percent-decoding", error.message
    error = assert_rule("QUERY-FORM-LENGTH") { Tana::Query.parse_form("a=12", 3) }
    assert_equal "form body: longer than 3 bytes", error.message
  end

  def test_error_message
    error = assert_rule("QUERY-UTF8") { Tana::Query.parse("a=1&b=%C3") }

    assert_equal "query: the pair at byte 4 is not UTF-8 after percent-decoding", error.message
  end

  # URLSearchParams get(name) returns the value of the first tuple.
  def test_lookup_returns_the_first_value
    query = Tana::Query.parse("a=1&b=2&a=3&c")

    assert_equal "1", query["a"]
    assert_equal "2", query["b"]
    assert_equal "", query["c"]
    assert_nil query["d"]
    assert_nil query["A"]
  end

  def test_lookup_uses_the_decoded_name
    query = Tana::Query.parse("tags%5B%5D=x&a+b=y")

    assert_equal "x", query["tags[]"]
    assert_equal "y", query["a b"]
    assert_nil query["tags%5B%5D"]
  end

  def test_values
    query = Tana::Query.parse("a=1&b=2&a=3&a=")

    assert_equal ["1", "3", ""], query.values("a")
    assert_equal ["2"], query.values("b")
    assert_equal [], query.values("c")
  end

  def test_index_out_of_range
    query = Tana::Query.parse("a=1")

    assert_raises(IndexError) { query.name(1) }
    assert_raises(IndexError) { query.value(1) }
    assert_raises(IndexError) { query.name(-1) }
  end

  def test_parse_does_not_change_the_input
    input = "a+b=%41".freeze
    Tana::Query.parse(input)

    assert_equal "a+b=%41", input
  end

  # Captures quoted from the boxcar tests (2026-11-25).
  # curl 8.7.1: curl -G --data-urlencode "q=café au lait"
  #   --data-urlencode "tags[]=a&b" --data-urlencode "pct=100%"
  def test_curl_form
    assert_equal [["q", "café au lait"], ["tags[]", "a&b"], ["pct", "100%"]],
      pairs("q=caf%c3%a9+au+lait&tags[]=a%26b&pct=100%25")
  end

  # Chrome 158 headless, GET form submit of the same three fields.
  def test_chrome_form
    assert_equal [["q", "café au lait"], ["tags[]", "a&b"], ["pct", "100%"]],
      pairs("q=caf%C3%A9+au+lait&tags%5B%5D=a%26b&pct=100%25")
  end

  def test_loads_the_query_parser_percent_decoding_and_the_error
    loaded = IO.popen([RbConfig.ruby, "-I", File.expand_path("../lib", __dir__), "-e", <<~RUBY], &:read)
      before = $LOADED_FEATURES.dup
      require "tana/query"
      puts ($LOADED_FEATURES - before).map { |path| File.basename(path) }.sort
    RUBY

    assert_equal ["error.rb", "percent.rb", "query.rb"], loaded.split("\n")
  end
end
