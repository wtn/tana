require "test_helper"
require "tana/version"

class TestVersion < Minitest::Test
  def test_package_versions_match
    spec = Gem::Specification.load("tana.gemspec")
    assert_equal Tana::VERSION, spec.version.to_s, "tana.gemspec"

    package = false
    version = nil
    File.foreach("spin.toml") do |line|
      line = line.strip
      package = line.match?(/\A\[package\]\s*(?:#.*)?\z/) if line.start_with?("[")
      next unless package

      version = line[/\Aversion\s*=\s*(["'])([^"']+)\1\s*(?:#.*)?\z/, 2]
      break if version
    end
    assert_equal Tana::VERSION, version, "spin.toml [package].version"
  end
end
