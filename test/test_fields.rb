require "test_helper"
require "tana/fields"

class TestFields < Minitest::Test
  include TanaTest

  def fields(*pairs)
    block = Tana::HTTP2::HPACK::Block.new
    pairs.each { |name, value| block.add_strings(name, value) }
    Tana::Fields.new(block)
  end

  def request
    fields(
      [":method", "GET"], [":path", "/"], ["accept", "text/html"], ["x-custom", "1"], ["cookie", "a=1"],
      ["accept", "*/*"], ["cookie", "b=2"], ["x-custom", "2"], ["user-agent", "curl/8.7.1"], ["x-empty", ""],
    )
  end

  def test_set_and_delete_known_fields_preserve_wire_order
    list = fields(["cookie", "a"], ["x-test", "b"], ["cookie", "c"], ["date", "d"])
    list.set("cookie", "e")
    assert_equal [["x-test", "b"], ["date", "d"], ["cookie", "e"]], list.enum_for(:each).to_a
    assert_equal 1, list.delete("Date")
    assert_equal 1, list.delete("cookie")
    assert_equal 0, list.delete("cookie")
    assert_rule("FIELDS-NAME") { list.set(":method", "POST") }
    assert_rule("FIELDS-VALUE") { list.set("cookie", " invalid") }
  end

  def test_count_names_and_values
    fields = request

    assert_equal 10, fields.count
    assert_equal ":method", fields.name(0)
    assert_equal "GET", fields.value(0)
    assert_equal "x-custom", fields.name(3)
    assert_same fields.block, fields.block
  end

  def test_read_by_name
    fields = request

    assert_equal "GET", fields[":method"]
    assert_equal "curl/8.7.1", fields["user-agent"]
    assert_equal "", fields["x-empty"]
    assert_nil fields["x-absent"]
    assert_nil fields["host"]
  end

  # RFC 9110 5.1
  def test_lookups_ignore_the_case_of_the_name
    fields = request

    assert_equal "curl/8.7.1", fields["User-Agent"]
    assert_equal "1, 2", fields["X-Custom"]
    assert_equal "a=1; b=2", fields["Cookie"]
    assert_equal ["text/html", "*/*"], fields.values("ACCEPT")
    assert fields.include?("X-Empty")
    refute fields.include?("X-Absent")
    assert_equal 2, fields.delete("X-CUSTOM")
    refute fields.include?("x-custom")
  end

  def test_known_fields_keep_their_values_and_ids_after_edits
    set = fields
    set.add("content-type", "text/plain")
    set.add("Content-Length", "4")
    set.add("set-cookie", "x=1")
    set.add("set-cookie", "y=2")
    assert_equal Tana::HTTP2::FieldName::CONTENT_TYPE, set.block.name_id(0)
    assert_equal ["x=1", "y=2"], set.values("set-cookie")
    assert_rule("FIELDS-VALUE") { set.add("content-type", "bad\rvalue") }
    assert_rule("FIELDS-NAME") { set.add(":path", "/") }
    set.delete("content-type")
    assert_equal "4", set["content-length"]
    set.clear
    assert_nil set["content-length"]
  end

  def test_long_field_bytes
    prefix = "abc-" * 20
    assert_equal prefix + "z", Tana::Fields.lowercase(prefix + "Z")
    value = prefix + "\t" + prefix
    set = fields
    set.add("x-title", value)
    assert_equal value, set["x-title"]
    (0..31).each do |byte|
      next if byte == 9

      assert_rule("FIELDS-VALUE") { set.add("x-title", prefix + byte.chr + prefix) }
    end
    assert_rule("FIELDS-VALUE") { set.add("x-title", prefix + "\x7f") }
    set.add("x-bytes", prefix.b + "\xff".b)
    assert_equal prefix.b + "\xff".b, set["x-bytes"]
  end

  def test_lowercase
    name = "x-a"

    assert_same name, Tana::Fields.lowercase(name)
    assert_equal "content-type", Tana::Fields.lowercase("Content-Type")
    assert_equal "x-\u212Aelvin", Tana::Fields.lowercase("X-\u212Aelvin")
  end

  def test_a_repeated_list_field_is_joined_with_a_comma
    fields = request

    assert_equal "text/html, */*", fields["accept"]
    assert_equal "1, 2", fields["x-custom"]
    assert_equal Encoding::BINARY, fields["accept"].encoding
  end

  # RFC 9113 8.2.3
  def test_cookie_fields_are_joined_with_a_semicolon
    assert_equal "a=1; b=2", request["cookie"]
    assert_equal "a=1", fields(["cookie", "a=1"])["cookie"]
  end

  def test_read_by_id
    fields = request

    assert_equal "/", fields.get(Tana::HTTP2::FieldName::PATH)
    assert_equal "a=1; b=2", fields.get(Tana::HTTP2::FieldName::COOKIE)
    assert_nil fields.get(Tana::HTTP2::FieldName::HOST)
  end

  def test_values
    fields = request

    assert_equal ["text/html", "*/*"], fields.values("accept")
    assert_equal ["1", "2"], fields.values("x-custom")
    assert_equal [], fields.values("x-absent")
  end

  def test_include
    fields = request

    assert fields.include?("accept")
    assert fields.include?("x-empty")
    refute fields.include?("x-absent")
    refute fields.include?("host")
  end

  def test_each
    seen = []
    fields(["host", "example.com"], ["x-a", "b"]).each { |name, value| seen << [name, value] }

    assert_equal [["host", "example.com"], ["x-a", "b"]], seen
  end

  def test_a_repeated_singleton_field_reads_as_the_first
    assert_equal "3", fields(["content-length", "3"], ["content-length", "4"])["content-length"]
  end

  def test_add_set_and_delete
    fields = fields(["x-a", "1"])
    fields.add("x-a", "2")
    fields.add("content-type", "text/plain")
    fields.add("set-cookie", "a=1")
    fields.add("set-cookie", "b=2")

    assert_equal "1, 2", fields["x-a"]
    assert_equal "a=1", fields["set-cookie"]
    assert_equal ["a=1", "b=2"], fields.values("set-cookie")

    fields.set("x-a", "3")
    fields.set("content-type", "text/html")
    fields.set("x-new", "n")
    assert_equal [["set-cookie", "a=1"], ["set-cookie", "b=2"], ["x-a", "3"], ["content-type", "text/html"], ["x-new", "n"]],
      Array.new(fields.count) { |i| [fields.name(i), fields.value(i)] }

    assert_equal 2, fields.delete("set-cookie")
    assert_equal 0, fields.delete("set-cookie")
    assert_equal 1, fields.delete("x-new")
    assert_equal 2, fields.count
    assert_equal (3 + 1 + 32) + (12 + 9 + 32), fields.block.size

    fields.clear
    assert_equal 0, fields.count
  end

  # RFC 9113 8.2.1
  def test_add_and_set_check_the_name_and_the_value
    fields = fields()

    ["x y", "", ":status", ":path", ":Path", "x:y", "café", "x\0", "\u212Aeep-alive"].each do |name|
      assert_rule("FIELDS-NAME") { fields.add(name, "v") }
      assert_rule("FIELDS-NAME") { fields.set(name, "v") }
    end
    ["a\nb", "a\rb", "a\0b", " a", "a\t"].each do |value|
      assert_rule("FIELDS-VALUE") { fields.add("x-a", value) }
      assert_rule("FIELDS-VALUE") { fields.set("content-type", value) }
    end
    fields.add("x-ok_1.~", "a b\tc")
    fields.add("x-empty", "")
    fields.add("x-utf8", "café")
    assert_equal 3, fields.count
  end

  # RFC 9113 8.2.1
  def test_add_and_set_store_the_name_in_lowercase
    fields = fields()
    fields.add("X-Upper", "1")
    fields.add("Set-Cookie", "a=1")
    fields.set("Content-Type", "text/plain")
    fields.set("CONTENT-TYPE", "text/html")

    assert_equal [["x-upper", "1"], ["set-cookie", "a=1"], ["content-type", "text/html"]],
      Array.new(fields.count) { |i| [fields.name(i), fields.value(i)] }
    assert_equal Tana::HTTP2::FieldName::CONTENT_TYPE, fields.block.name_id(2)
  end

  def test_policies
    assert_equal Tana::Fields::SEPARATE, Tana::Fields.policy(Tana::HTTP2::FieldName::SET_COOKIE)
    assert_equal Tana::Fields::SINGLETON, Tana::Fields.policy(Tana::HTTP2::FieldName::CONTENT_LENGTH)
    assert_equal Tana::Fields::SINGLETON, Tana::Fields.policy(Tana::HTTP2::FieldName::CONTENT_TYPE)
    assert_equal Tana::Fields::SINGLETON, Tana::Fields.policy(Tana::HTTP2::FieldName::HOST)
    assert_equal Tana::Fields::PSEUDO, Tana::Fields.policy(Tana::HTTP2::FieldName::METHOD)
    assert_equal Tana::Fields::PSEUDO, Tana::Fields.policy(Tana::HTTP2::FieldName::PROTOCOL)
    assert_equal Tana::Fields::JOINED, Tana::Fields.policy(Tana::HTTP2::FieldName::COOKIE)
    assert_equal Tana::Fields::LIST, Tana::Fields.policy(Tana::HTTP2::FieldName.id("accept"))
    assert_equal Tana::Fields::LIST, Tana::Fields.policy(Tana::HTTP2::FieldName.id("x-forwarded-for"))
    assert_equal Tana::Fields::LIST, Tana::Fields.policy(0)
  end

  def test_check_passes_repeated_list_fields
    request.check
    fields.check
  end

  def test_check_refuses_a_repeated_singleton_field
    ["content-length", "content-type", "host"].each do |name|
      error = assert_rule("FIELDS-SINGLETON-REPEATED") { fields([name, "1"], ["x-a", "b"], [name, "1"]).check }

      assert_includes error.message, name
    end
  end

  # RFC 9113 8.3
  def test_check_refuses_a_repeated_pseudo_header_field
    [":method", ":scheme", ":authority", ":path", ":protocol", ":status"].each do |name|
      assert_rule("FIELDS-PSEUDO-REPEATED") { fields([name, "a"], [name, "a"]).check }
    end
  end

  def test_check_large_block
    block = Tana::HTTP2::HPACK::Block.new
    block.add_strings(":method", "GET")
    block.add_strings(":path", "/")
    block.add_strings("host", "example.com")
    block.add_strings("content-type", "text/plain")
    1000.times { block.add_strings("x-a", "1") }
    large = Tana::Fields.new(block)
    large.check

    block.add_strings("host", "other.example")
    assert_rule("FIELDS-SINGLETON-REPEATED") { large.check }
  end
end
