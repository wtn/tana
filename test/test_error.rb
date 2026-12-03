require "test_helper"
require "tana/error"

class TestError < Minitest::Test
  def test_carries_the_rule_and_the_message
    error = Tana::Error.new("HPACK-INDEX-ZERO", "index 0 in an indexed header field")

    assert_kind_of StandardError, error
    assert_equal "HPACK-INDEX-ZERO", error.rule
    assert_equal "index 0 in an indexed header field", error.message
  end

  def test_loads_no_other_file
    loaded = IO.popen([RbConfig.ruby, "-I", File.expand_path("../lib", __dir__), "-e", <<~RUBY], &:read)
      before = $LOADED_FEATURES.dup
      require "tana/error"
      puts ($LOADED_FEATURES - before).map { |path| File.basename(path) }
    RUBY

    assert_equal ["error.rb"], loaded.split("\n")
  end
end
