$LOAD_PATH.unshift File.expand_path("../lib", __dir__)

require "minitest/autorun"

module TanaTest
  CAPTURES = File.expand_path("captures/data", __dir__)

  def hex(text)
    [text.delete(" \n")].pack("H*")
  end

  def unhex(bytes)
    bytes.unpack1("H*")
  end

  def binary(text)
    String.new(text, encoding: Encoding::BINARY)
  end

  def assert_rule(rule, &block)
    error = assert_raises(Tana::Error, &block)
    assert_equal rule, error.rule
    error
  end
end
