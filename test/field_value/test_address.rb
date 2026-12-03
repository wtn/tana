require "test_helper"
require "tana/field_value/address"

class TestAddress < Minitest::Test
  include TanaTest

  def ipv4?(text)
    Tana::FieldValue::Address.ipv4?(text, 0, text.bytesize)
  end

  def ipv6?(text)
    Tana::FieldValue::Address.ipv6?(text, 0, text.bytesize)
  end

  def test_ipv4
    ["0.0.0.0", "127.0.0.1", "192.0.2.43", "255.255.255.255", "1.2.3.4", "10.0.0.9", "100.20.3.0"].each do |text|
      assert ipv4?(text), text
    end
  end

  def test_not_ipv4
    [
      "", "1", "1.2.3", "1.2.3.4.5", "1.2.3.", ".1.2.3", "1..2.3", "256.1.1.1", "1.1.1.256", "999.1.1.1",
      "01.2.3.4", "1.2.3.04", "00.0.0.0", "1.2.3.0004", "1.2.3.4 ", " 1.2.3.4", "1.2.3.a", "a.b.c.d",
      "1.2.3.4:80", "0x7f.0.0.1", "1.2.3.-4", "::1",
    ].each do |text|
      refute ipv4?(text), text
    end
  end

  def test_ipv6
    [
      "::", "::1", "1::", "2001:db8::1", "2001:db8:cafe::17", "2001:db8:0:0:0:0:0:1", "1:2:3:4:5:6:7:8",
      "2001:DB8::ABCD", "::ffff:192.0.2.1", "2001:db8::192.0.2.1", "::192.0.2.1", "1:2:3:4:5:6:192.0.2.1",
      "1:2:3:4:5:6:7::", "::2:3:4:5:6:7:8", "1::3:4:5:6:7:8", "1:2:3:4:5::192.0.2.1", "fe80::1", "0:0:0:0:0:0:0:0",
    ].each do |text|
      assert ipv6?(text), text
    end
  end

  def test_not_ipv6
    [
      "", ":", ":::", "1:::", ":::1", "1::2::3", "1:2:3:4:5:6:7:8:9", "1:2:3:4:5:6:7", "1:2:3:4:5:6:7:8::",
      "::1:2:3:4:5:6:7:8", "1:", ":1", "1:2:3:4:5:6:7:", ":1:2:3:4:5:6:7", "12345::", "::12345", "g::", "::g",
      "fe80::1%25en0", "fe80::1%en0", "[::1]", "::1 ", " ::1", "1.2.3.4", "::1.2.3", "::256.1.1.1", "::01.2.3.4",
      "1:2:3:4:5:6:7:192.0.2.1", "1:2:3:4:5:6:7::192.0.2.1", "192.0.2.1::", "::192.0.2.1:1", "1:2:3:4:5:192.0.2.1",
      "::ffff:192.0.2.1.5",
    ].each do |text|
      refute ipv6?(text), text
    end
  end

  def test_a_range_of_a_longer_string
    text = "for=\"[2001:db8::1]:4711\";by=192.0.2.43"
    assert Tana::FieldValue::Address.ipv6?(text, 6, 11)
    refute Tana::FieldValue::Address.ipv6?(text, 5, 12)
    refute Tana::FieldValue::Address.ipv6?(text, 6, 12)
    assert Tana::FieldValue::Address.ipv4?(text, 28, 10)
    refute Tana::FieldValue::Address.ipv4?(text, 27, 11)
    refute Tana::FieldValue::Address.ipv4?(text, 28, 8)
  end
end
