require "test_helper"
require "tana/server/networks"

class TestServerNetworks < Minitest::Test
  include TanaTest

  Networks = Tana::Server::Networks

  def networks(*entries)
    Networks.new(entries)
  end

  def test_exact_addresses
    list = networks("192.0.2.7", "2001:db8::1")

    assert list.include?("192.0.2.7")
    refute list.include?("192.0.2.8")
    assert list.include?("2001:db8::1")
    refute list.include?("2001:db8::2")
    refute networks.include?("192.0.2.7")
  end

  def test_ipv4_prefix
    list = networks("10.20.0.0/16", "192.0.2.128/25")

    assert list.include?("10.20.0.0")
    assert list.include?("10.20.255.255")
    refute list.include?("10.21.0.0")
    refute list.include?("10.19.255.255")
    assert list.include?("192.0.2.128")
    assert list.include?("192.0.2.255")
    refute list.include?("192.0.2.127")
  end

  def test_ipv6_prefix
    list = networks("2001:db8:aa00::/40", "fd00::/8", "2001:db8::8000:0/97")

    assert list.include?("2001:db8:aa00::1")
    assert list.include?("2001:db8:aaff:ffff:ffff:ffff:ffff:ffff")
    refute list.include?("2001:db8:ab00::1")
    assert list.include?("fd12:3456::9")
    refute list.include?("fe80::1")
    assert list.include?("2001:db8::8000:1")
    refute list.include?("2001:db8::7fff:ffff")
  end

  def test_zero_length_prefixes
    assert networks("0.0.0.0/0").include?("203.0.113.9")
    refute networks("0.0.0.0/0").include?("::1")
    assert networks("::/0").include?("2001:db8::1")
    refute networks("::/0").include?("203.0.113.9")
  end

  # An address is compared by value: the spellings of ::1.
  def test_spellings_of_one_address
    list = networks("0:0:0:0:0:0:0:1", "2001:DB8::A")

    assert list.include?("::1")
    assert list.include?("0000:0000:0000:0000:0000:0000:0000:0001")
    assert list.include?("2001:db8::a")
    assert list.include?("2001:db8:0:0:0:0:0:a")
    assert networks("::1").include?("0:0:0:0:0:0:0:1")
  end

  # An IPv4-mapped IPv6 address is the IPv4 address, in an entry and
  # in a peer.
  def test_ipv4_mapped_addresses
    assert networks("192.0.2.0/24").include?("::ffff:192.0.2.9")
    assert networks("::ffff:192.0.2.0/120").include?("192.0.2.9")
    assert networks("::ffff:192.0.2.9").include?("192.0.2.9")
    refute networks("::ffff:192.0.2.0/120").include?("192.0.3.9")
    assert networks("::ffff:c000:209").include?("192.0.2.9")
  end

  def test_ipv6_with_a_dotted_tail
    assert networks("64:ff9b::/96").include?("64:ff9b::192.0.2.1")
    assert networks("64:ff9b::c000:201").include?("64:ff9b::192.0.2.1")
  end

  def test_text_that_is_no_address_is_outside
    list = networks("10.0.0.0/8", "::/0")

    ["", "unknown", "_hidden", "10.0.0", "10.0.0.1.2", "10.0.0.256", "10.0.0.01", "1:2:3:4:5:6:7:8:9", ":::1", "1::2::3", "12345::", "g::1", "[::1]",
     "fe80::1%lo0", "10.0.0.1/8", "::1/128", "1.2.3.4:80", "::ffff:1.2.3", ":1", "1:", "1:2:3:4:5:6:7"].each do |text|
      refute list.include?(text), text
    end
  end

  def test_malformed_entries
    ["", "10.0.0.0/33", "10.0.0.0/", "10.0.0.0/8/8", "10.0.0/8", "::1/129", "::g", "localhost", "10.0.0.0/-1", "10.0.0.0/08x", "::ffff:10.0.0.0/8",
     "fe80::1%lo0", "[::1]", " 10.0.0.1", "10.0.0.0/1 "].each do |entry|
      error = assert_rule("PROXY-ADDRESS") { networks(entry) }

      assert_includes error.message, entry.inspect
    end
  end

  def test_count
    assert_equal 2, networks("10.0.0.0/8", "::1").count
  end
end
