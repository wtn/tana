require "test_helper"
require "tana/field_value/range"

class TestRange < Minitest::Test
  include TanaTest

  IGNORED = Tana::FieldValue::Range::IGNORED
  BYTES = Tana::FieldValue::Range::BYTES

  def setup
    @parser = Tana::FieldValue::Range.new
  end

  # [first, last, suffix] of a single byte range.
  def range(value)
    assert_equal BYTES, @parser.parse(value)
    assert_equal BYTES, @parser.kind
    [@parser.first, @parser.last, @parser.suffix]
  end

  # "Add a range header" of WHATWG Fetch: bytes=first- and
  # bytes=first-last.
  def test_int_range
    assert_equal [0, 499, -1], range("bytes=0-499")
    assert_equal [500, 999, -1], range("bytes=500-999")
    assert_equal [0, 0, -1], range("bytes=0-0")
    assert_equal [9500, -1, -1], range("bytes=9500-")
    assert_equal [0, -1, -1], range("bytes=0-")
  end

  def test_suffix_range
    assert_equal [-1, -1, 500], range("bytes=-500")
    assert_equal [-1, -1, 0], range("bytes=-0")
  end

  def test_unit_without_case
    assert_equal [0, 9, -1], range("Bytes=0-9")
    assert_equal [0, 9, -1], range("BYTES=0-9")
  end

  def test_large_positions
    assert_equal [0, 999_999_999_999_999_999, -1], range("bytes=0-999999999999999999")
    assert_equal [7, -1, -1], range("bytes=000000000000000000000007-")
    assert_rule("RANGE-POSITION") { @parser.parse("bytes=0-1000000000000000000") }
    assert_rule("RANGE-POSITION") { @parser.parse("bytes=-1000000000000000000") }
  end

  # RFC 9110 14.1.2: the examples with more than one range.
  def test_multiple_ranges_are_ignored
    ["bytes=0-0,-1", "bytes=0-999, 4500-5499, -1000", "bytes=500-600,601-999", "bytes=0-1 ,\t2-3", "bytes=5-,0-1"].each do |value|
      assert_equal IGNORED, @parser.parse(value), value
      assert_equal IGNORED, @parser.kind
      assert_equal [-1, -1, -1], [@parser.first, @parser.last, @parser.suffix]
    end
  end

  # RFC 9110 14.2: an origin server ignores a range unit that it does
  # not understand.
  def test_other_units_are_ignored
    ["items=0-5", "seconds=10-20", "x=abc", "pages=1-2,4", "byte=0-1", "bytess=0-1"].each do |value|
      assert_equal IGNORED, @parser.parse(value), value
    end
  end

  def test_syntax
    [
      "", "bytes", "bytes=", "bytes=-", "bytes=5", "bytes=a-b", "bytes=0-1-2", "bytes=0-1x", "bytes= 0-1", "bytes =0-1",
      "bytes=0 -1", "bytes=0- 1", "bytes=0-1 ", " bytes=0-1", "bytes=0-1,", "bytes=,0-1", "bytes=0-1,,2-3", "bytes=0-1;2-3",
      "bytes=+1-2", "bytes=0x1-2", "bytes=1.0-2", "=0-1", "bytes=0-1, x", "bytes=--1", "by tes=0-1", "items=", "items=a b",
      "items=a,,b", "bytes=0-1\n", "bytes=٠-١",
    ].each do |value|
      assert_rule("RANGE-SYNTAX") { @parser.parse(value) }
    end
  end

  # RFC 9110 14.1.1: an int-range with a last-pos below the first-pos
  # is invalid.
  def test_invalid_range
    assert_rule("RANGE-INVALID") { @parser.parse("bytes=5-4") }
    assert_rule("RANGE-INVALID") { @parser.parse("bytes=0-1,9-8") }
  end

  def test_length_limit
    value = "bytes=0-1#{",0-1" * 30}, 2-3"

    assert_operator value.bytesize, :<=, 256
    assert_equal IGNORED, @parser.parse(value)
    assert_rule("RANGE-LENGTH") { @parser.parse("bytes=0-1#{",0-1" * 63}") }
  end

  def test_satisfiable
    @parser.parse("bytes=0-499")

    assert @parser.satisfiable?(10_000)
    assert_equal [0, 500], [@parser.offset(10_000), @parser.length(10_000)]
    assert_equal [0, 100], [@parser.offset(100), @parser.length(100)]
    assert @parser.satisfiable?(1)
    refute @parser.satisfiable?(0)

    @parser.parse("bytes=9500-")

    assert_equal [9500, 500], [@parser.offset(10_000), @parser.length(10_000)]
    refute @parser.satisfiable?(9500)
    assert @parser.satisfiable?(9501)
  end

  def test_satisfiable_suffix
    @parser.parse("bytes=-500")

    assert_equal [9500, 500], [@parser.offset(10_000), @parser.length(10_000)]
    assert_equal [0, 100], [@parser.offset(100), @parser.length(100)]
    refute @parser.satisfiable?(0)
    assert_equal [-1, 0], [@parser.offset(0), @parser.length(0)]

    @parser.parse("bytes=-0")

    refute @parser.satisfiable?(100)
    refute @parser.satisfiable?(0)
  end

  def test_offset_of_an_unsatisfiable_range
    @parser.parse("bytes=100-200")

    assert_equal(-1, @parser.offset(100))
    assert_equal 0, @parser.length(100)
    @parser.parse("items=1-2")

    refute @parser.satisfiable?(100)
    assert_equal(-1, @parser.offset(100))
  end

  def test_state_after_an_error
    @parser.parse("bytes=0-499")
    assert_rule("RANGE-SYNTAX") { @parser.parse("bytes=0") }

    assert_equal IGNORED, @parser.kind
    assert_equal [-1, -1, -1], [@parser.first, @parser.last, @parser.suffix]
    refute @parser.satisfiable?(100)
  end

  def test_error_message
    error = assert_rule("RANGE-SYNTAX") { @parser.parse("bytes=0-1x") }

    assert_equal "Range: expected \",\" at byte 9", error.message
  end

  def test_loads_the_parser_and_the_error
    loaded = IO.popen([RbConfig.ruby, "-I", File.expand_path("../../lib", __dir__), "-e", <<~RUBY], &:read)
      before = $LOADED_FEATURES.dup
      require "tana/field_value/range"
      puts ($LOADED_FEATURES - before).map { |path| File.basename(path) }.sort
    RUBY

    assert_equal ["error.rb", "range.rb"], loaded.split("\n")
  end
end
