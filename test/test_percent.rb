require "test_helper"
require "tana/percent"

class TestPercent < Minitest::Test
  include TanaTest

  def decode(text, plus: false)
    Tana::Percent.decode(text, 0, text.bytesize, plus)
  end

  def test_text_with_no_escape
    assert_equal "abc", decode("abc")
    assert_equal "", decode("")
  end

  def test_escapes
    assert_equal "A+/ ", decode("%41%2b%2F%20")
    assert_equal "a&b=c", decode("a%26b%3Dc")
    assert_equal "\u0000", decode("%00")
  end

  # WHATWG URL 1.3, percent-decode: a "%" that two hex digits do not
  # follow is appended as it is.
  def test_percent_without_two_hex_digits
    assert_equal "100%", decode("100%")
    assert_equal "%4", decode("%4")
    assert_equal "%zz1", decode("%zz1")
    assert_equal "%4g", decode("%4g")
    assert_equal "%A", decode("%%41")
    assert_equal "%", decode("%")
  end

  def test_plus
    assert_equal "a+b", decode("a+b")
    assert_equal "a b", decode("a+b", plus: true)
    assert_equal "+", decode("%2B", plus: true)
    assert_equal " %", decode("+%", plus: true)
  end

  def test_result_is_utf8
    ["abc", "%C3%A9", "a+b"].each do |text|
      assert_equal Encoding::UTF_8, decode(text, plus: true).encoding
      assert_equal Encoding::UTF_8, decode(binary(text), plus: true).encoding
    end
    assert_equal "été", decode("%C3%A9t%c3%a9")
    assert_equal "été", decode(binary("ét%C3%A9"))
  end

  def test_invalid_utf8_is_left_to_the_caller
    refute_predicate decode("%C3"), :valid_encoding?
    refute_predicate decode(binary("\xff")), :valid_encoding?
    assert_predicate decode("%EF%BB%BFx"), :valid_encoding?
  end

  def test_byte_range
    text = "a=%41+b&c"

    assert_equal "A b", Tana::Percent.decode(text, 2, 5, true)
    assert_equal "%4", Tana::Percent.decode(text, 2, 2, true)
    assert_equal "", Tana::Percent.decode(text, 9, 0, true)
  end

  def test_input_is_not_changed
    text = "a+%41".freeze
    decode(text, plus: true)

    assert_equal "a+%41", text
  end

  def test_hex
    assert_equal 0, Tana::Percent.hex(0x30)
    assert_equal 9, Tana::Percent.hex(0x39)
    assert_equal 10, Tana::Percent.hex(0x41)
    assert_equal 15, Tana::Percent.hex(0x46)
    assert_equal 10, Tana::Percent.hex(0x61)
    assert_equal 15, Tana::Percent.hex(0x66)
    [0x2f, 0x3a, 0x40, 0x47, 0x60, 0x67].each { |byte| assert_equal(-1, Tana::Percent.hex(byte)) }
  end

  def test_loads_no_other_file
    loaded = IO.popen([RbConfig.ruby, "-I", File.expand_path("../lib", __dir__), "-e", <<~RUBY], &:read)
      before = $LOADED_FEATURES.dup
      require "tana/percent"
      puts ($LOADED_FEATURES - before).map { |path| File.basename(path) }
    RUBY

    assert_equal ["percent.rb"], loaded.split("\n")
  end
end
