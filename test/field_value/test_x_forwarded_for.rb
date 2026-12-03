require "test_helper"
require "tana/field_value/x_forwarded_for"

class TestXForwardedFor < Minitest::Test
  include TanaTest

  def setup
    @parser = Tana::FieldValue::XForwardedFor.new
  end

  def addresses(value)
    count = @parser.parse(value)
    assert_equal count, @parser.count
    Array.new(count) { |i| @parser.address(i) }
  end

  def test_one_address
    assert_equal 1, @parser.parse("192.0.2.1")
    assert_equal 1, @parser.count
    assert_equal "192.0.2.1", @parser.address(0)
  end

  # Two x-forwarded-for fields, joined by Tana::Fields
  # (curl-repeat.txt, haproxy-repeat.txt, nginx-repeat.txt).
  def test_joined_fields
    assert_equal ["192.0.2.1", "198.51.100.2"], addresses("192.0.2.1, 198.51.100.2")
  end

  def test_list_whitespace
    assert_equal ["192.0.2.1", "198.51.100.2", "203.0.113.3"], addresses("192.0.2.1,198.51.100.2 ,\t203.0.113.3")
    assert_equal ["192.0.2.1"], addresses(" \t192.0.2.1 \t")
  end

  def test_ipv6
    assert_equal ["2001:db8::1", "::1", "::ffff:192.0.2.1", "192.0.2.1"], addresses("2001:db8::1, ::1, ::ffff:192.0.2.1, 192.0.2.1")
  end

  def test_right_to_left
    @parser.parse("203.0.113.9, 2001:db8::7, 10.0.0.2")
    seen = []
    i = @parser.count - 1
    while i >= 0
      seen << @parser.address(i)
      i -= 1
    end

    assert_equal ["10.0.0.2", "2001:db8::7", "203.0.113.9"], seen
  end

  def test_empty_element
    ["", " ", ",", "192.0.2.1,", ",192.0.2.1", "192.0.2.1,,192.0.2.2", "192.0.2.1, ,192.0.2.2", "192.0.2.1, "].each do |value|
      assert_rule("XFF-EMPTY-ELEMENT") { @parser.parse(value) }
    end
  end

  def test_not_an_address
    [
      "unknown", "example.test", "192.0.2.1:8080", "[2001:db8::1]", "[2001:db8::1]:8080", "256.0.0.1", "01.2.3.4",
      "1.2.3", "192.0.2.1 192.0.2.2", "192.0.2.1;192.0.2.2", "\"192.0.2.1\"", "_hidden", "fe80::1%en0", ":::",
      "192.0.2.1, x", "192.0.2.1\n", "192.0.2.¹",
    ].each do |value|
      assert_rule("XFF-ADDRESS") { @parser.parse(value) }
    end
  end

  def test_element_limit
    assert_equal 16, @parser.parse((["192.0.2.1"] * 16).join(", "))
    assert_equal "192.0.2.1", @parser.address(15)
    assert_rule("XFF-ELEMENTS") { @parser.parse((["192.0.2.1"] * 17).join(",")) }
  end

  def test_length_limit
    value = "192.0.2.1,#{" " * 2029}192.0.2.2"

    assert_equal 2048, value.bytesize
    assert_equal ["192.0.2.1", "192.0.2.2"], addresses(value)
    assert_rule("XFF-LENGTH") { @parser.parse(" #{value}") }
  end

  def test_reuse
    @parser.parse("192.0.2.1, 192.0.2.2, 192.0.2.3")

    assert_equal ["2001:db8::1"], addresses("2001:db8::1")
    assert_raises(IndexError) { @parser.address(1) }
    assert_raises(IndexError) { @parser.address(-1) }
  end

  def test_count_after_an_error
    @parser.parse("192.0.2.1, 192.0.2.2")
    assert_rule("XFF-ADDRESS") { @parser.parse("192.0.2.9, x") }

    assert_equal 0, @parser.count
    assert_raises(IndexError) { @parser.address(0) }
  end

  def test_error_message
    error = assert_rule("XFF-ADDRESS") { @parser.parse("192.0.2.1, x") }

    assert_equal "X-Forwarded-For: the element at byte 11 is not an IP address", error.message
  end
end
