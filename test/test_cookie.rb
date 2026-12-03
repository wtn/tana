require "test_helper"
require "tana/cookie"

class TestCookie < Minitest::Test
  include TanaTest

  def pairs(value)
    cookie = Tana::Cookie.parse(value)
    Array.new(cookie.count) { |i| [cookie.name(i), cookie.value(i)] }
  end

  def skipped(value)
    Tana::Cookie.parse(value).skipped
  end

  def test_one_pair
    assert_equal [["SID", "31d4d96e407aad42"]], pairs("SID=31d4d96e407aad42")
    assert_equal 0, skipped("SID=31d4d96e407aad42")
  end

  # The cookie-string of rfc6265bis 4.2.1, and the three cookie fields
  # joined by Tana::Fields (curl-cookies.txt, haproxy-cookies.txt,
  # nginx-cookies.txt).
  def test_pairs
    assert_equal [["a", "1"], ["b", "2"], ["c", "3"]], pairs("a=1; b=2; c=3")
    assert_equal [["SID", "31d4d96e407aad42"], ["lang", "en-US"]], pairs("SID=31d4d96e407aad42; lang=en-US")
  end

  def test_empty_field
    assert_equal [], pairs("")
    assert_equal 0, skipped("")
  end

  def test_space_and_tab_are_stripped
    assert_equal [["a", "1"], ["b", "2"], ["c", "3"]], pairs("a=1;b=2;\tc=3 ")
    assert_equal [["a", "1"], ["b", "2"]], pairs(" a = 1 ;\tb\t=\t2\t")
    assert_equal [["a", "x y"], ["b c", "2"]], pairs("a=x y; b c=2")
  end

  def test_split_at_the_first_equals_sign
    assert_equal [["a", "b=c"], ["t", "abc=="]], pairs("a=b=c; t=abc==")
  end

  def test_empty_value
    assert_equal [["a", ""], ["b", ""]], pairs("a=; b= ")
    assert_equal 0, skipped("a=; b= ")
  end

  def test_no_quote_removal
    assert_equal [["a", "\"1\""], ["b", "\"x y\""]], pairs("a=\"1\"; b=\"x y\"")
  end

  def test_no_percent_decoding
    assert_equal [["a", "%20+%3B"], ["%61", "1"]], pairs("a=%20+%3B; %61=1")
  end

  def test_no_comma_splitting
    assert_equal [["a", "1,b=2"], ["c", "3"]], pairs("a=1,b=2; c=3")
  end

  def test_version_is_a_pair
    assert_equal [["$Version", "1"], ["a", "1"], ["$Path", "/"]], pairs("$Version=1; a=1; $Path=/")
  end

  def test_bytes_outside_the_cookie_octets
    assert_equal [["a", "x\\y"], ["b", "é"], ["c[0]", "{\"k\":1}"]], pairs("a=x\\y; b=é; c[0]={\"k\":1}")
  end

  def test_empty_pieces_are_not_counted
    assert_equal [["a", "1"], ["b", "2"]], pairs("a=1; ; b=2;")
    assert_equal 0, skipped("; a=1;; b=2; \t;")
  end

  # A cookie with an empty name is sent as its value alone
  # (rfc6265bis 5.8.3 step 6).
  def test_piece_with_no_equals_sign_is_skipped
    assert_equal [["a", "1"], ["b", "2"]], pairs("a=1; nameless; b=2")
    assert_equal 1, skipped("a=1; nameless; b=2")
    assert_equal 1, skipped("nameless")
  end

  def test_empty_name_is_skipped
    assert_equal [["b", "2"]], pairs("=1; b=2; =")
    assert_equal 2, skipped("=1; b=2; =")
    assert_equal 1, skipped(" \t=1")
  end

  # rfc6265bis 5.7 step 3: %x00-08 / %x0A-1F / %x7F.
  def test_control_characters_are_skipped
    ["a=1\u0000", "a\u0001=1", "a=\n1", "a=1\r", "a=\u001f", "a=\u007f", "\u0008a=1"].each do |piece|
      cookie = Tana::Cookie.parse("x=1; #{piece}; y=2")

      assert_equal 2, cookie.count, piece.inspect
      assert_equal 1, cookie.skipped, piece.inspect
      assert_equal "2", cookie["y"]
    end
    assert_equal [["a", "1\t2"]], pairs("a=1\t2")
  end

  # rfc6265bis 5.6 step 5: the name and the value together are at most
  # 4096 octets.
  def test_oversized_pair_is_skipped
    fits = "big=#{"x" * 4093}"
    over = "big=#{"x" * 4094}"

    assert_equal [["a", "1"], ["big", "x" * 4093], ["b", "2"]], pairs("a=1; #{fits}; b=2")
    assert_equal 0, skipped("a=1; #{fits}; b=2")
    assert_equal [["a", "1"], ["b", "2"]], pairs("a=1; #{over}; b=2")
    assert_equal 1, skipped("a=1; #{over}; b=2")
    assert_equal 1, skipped("#{"n" * 4096}=1")
    assert_equal 0, skipped("#{"n" * 4096}=")
  end

  def test_pairs_past_the_limit_are_skipped
    value = Array.new(Tana::Cookie::MAX_PAIRS + 2) { |i| "c#{i}=#{i}" }.join("; ")
    cookie = Tana::Cookie.parse(value)

    assert_equal Tana::Cookie::MAX_PAIRS, cookie.count
    assert_equal 2, cookie.skipped
    assert_equal "0", cookie["c0"]
    assert_equal (Tana::Cookie::MAX_PAIRS - 1).to_s, cookie["c#{Tana::Cookie::MAX_PAIRS - 1}"]
    assert_nil cookie["c#{Tana::Cookie::MAX_PAIRS}"]
  end

  def test_lookup_returns_the_first_value
    cookie = Tana::Cookie.parse("a=1; b=2; a=3; ab=4")

    assert_equal "1", cookie["a"]
    assert_equal "2", cookie["b"]
    assert_equal "4", cookie["ab"]
    assert_nil cookie["c"]
    assert_nil cookie["A"]
    assert_nil cookie[""]
  end

  def test_lookup_after_a_skipped_pair
    cookie = Tana::Cookie.parse("sid\u0000=evil; sid; =x; sid=good")

    assert_equal "good", cookie["sid"]
    assert_equal 3, cookie.skipped
  end

  def test_names_and_values_are_utf8
    cookie = Tana::Cookie.parse(binary("a=1; caf\xC3\xA9=\xC3\xA9t\xC3\xA9"))

    assert_equal "1", cookie["a"]
    assert_equal "été", cookie["café"]
    [cookie.name(0), cookie.value(0), cookie.name(1), cookie.value(1), cookie["a"]].each do |text|
      assert_equal Encoding::UTF_8, text.encoding
      assert_predicate text, :valid_encoding?
    end
  end

  def test_pair_that_is_not_utf8_is_skipped
    cookie = Tana::Cookie.parse(binary("a=1; b=\xff\xfe; c\xC3=2; d=\xC3\xA9; e=\xC0\xAF"))

    assert_equal 2, cookie.count
    assert_equal 3, cookie.skipped
    assert_equal "1", cookie["a"]
    assert_equal "é", cookie["d"]
    assert_nil cookie["b"]
  end

  def test_input_keeps_its_encoding
    value = binary("a=1")
    Tana::Cookie.parse(value)

    assert_equal Encoding::BINARY, value.encoding
  end

  def test_index_out_of_range
    cookie = Tana::Cookie.parse("a=1")

    assert_raises(IndexError) { cookie.name(1) }
    assert_raises(IndexError) { cookie.value(1) }
    assert_raises(IndexError) { cookie.name(-1) }
  end

  def test_parse_does_not_change_the_input
    value = " a = 1 ".freeze
    Tana::Cookie.parse(value)

    assert_equal " a = 1 ", value
  end

  def test_loads_no_other_file
    loaded = IO.popen([RbConfig.ruby, "-I", File.expand_path("../lib", __dir__), "-e", <<~RUBY], &:read)
      before = $LOADED_FEATURES.dup
      require "tana/cookie"
      puts ($LOADED_FEATURES - before).map { |path| File.basename(path) }
    RUBY

    assert_equal ["cookie.rb"], loaded.split("\n")
  end

  def test_pairs_past_the_length_limit_are_skipped
    value = "first=1; #{(["pad=#{"p" * 4000}"] * 10).join("; ")}; last=1"
    cookie = Tana::Cookie.parse(value)
    assert_equal "1", cookie["first"]
    assert_nil cookie["last"]
    assert_equal 10, cookie.count
    assert_equal 1, cookie.skipped
  end
end
