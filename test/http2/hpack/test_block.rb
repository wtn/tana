require "support/hpack_helper"

class TestBlock < Minitest::Test
  include HPACKTest

  def block_with(*fields)
    block = Tana::HTTP2::HPACK::Block.new
    fields.each { |name, value| block.add_strings(name, value) }
    block
  end

  def test_a_new_block_is_empty
    block = Tana::HTTP2::HPACK::Block.new

    assert_equal 0, block.count
    assert_equal 0, block.size
    assert_equal Encoding::BINARY, block.bytes.encoding
  end

  def test_add_strings
    block = block_with(["cookie", "a=1"], ["x-custom", "v"], ["x-text", "café"])

    assert_equal [["cookie", "a=1"], ["x-custom", "v"], ["x-text", "café".b]], pairs(block)
    assert_equal [Tana::HTTP2::FieldName::COOKIE, 0, 0], Array.new(3) { |i| block.name_id(i) }
    assert_equal [-1, 3, 12], Array.new(3) { |i| block.name_offset(i) }
    assert_equal [6, 8, 6], Array.new(3) { |i| block.name_length(i) }
    assert_equal [0, 11, 18], Array.new(3) { |i| block.value_offset(i) }
    assert_equal [3, 1, 5], Array.new(3) { |i| block.value_length(i) }
    assert_equal "a=1x-customvx-textcafé".b, block.bytes
    assert_equal (6 + 3 + 32) + (8 + 1 + 32) + (6 + 5 + 32), block.size
  end

  def test_name_and_value_comparison
    block = block_with(["cookie", "a=1"], ["x-custom", "v"])

    assert block.name_equal?(0, "cookie")
    refute block.name_equal?(0, "cookies")
    refute block.name_equal?(0, "x-custom")
    assert block.name_equal?(1, "x-custom")
    refute block.name_equal?(1, "x-custon")
    assert block.value_equal?(0, "a=1")
    refute block.value_equal?(0, "a=2")
    refute block.value_equal?(1, "")
  end

  def test_truncate
    block = block_with(["cookie", "a=1"], ["x-custom", "v"], ["x-text", "t"])
    block.truncate(1, 3)

    assert_equal [["cookie", "a=1"]], pairs(block)
    assert_equal 6 + 3 + 32, block.size
    assert_equal "a=1", block.bytes

    block.add_strings("x-b", "2")
    assert_equal [["cookie", "a=1"], ["x-b", "2"]], pairs(block)
  end

  def test_clear_keeps_the_block_usable
    block = block_with(["cookie", "a=1"], ["x-custom", "v"])
    block.clear

    assert_equal 0, block.count
    assert_equal 0, block.size
    assert_equal "", block.bytes

    block.add_strings("x-b", "2")
    assert_equal [["x-b", "2"]], pairs(block)
  end
end
