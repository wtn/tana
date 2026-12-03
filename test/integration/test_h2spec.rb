require "test_helper"
require "rbconfig"

# h2spec 2.6.0 against the cleartext listener. Skipped where h2spec is
# not installed. The cases that fail are the recorded deviations in
# docs/policy/connection.md.
class TestH2spec < Minitest::Test
  DEVIATIONS = [
    "Sends HEADERS frame that depends on itself",
    "Sends PRIORITY frame that depend on itself",
  ].freeze

  def test_h2spec
    skip "h2spec is not installed" unless system("h2spec", "--version", out: File::NULL, err: File::NULL)

    root = File.expand_path("../..", __dir__)
    output = IO.popen([RbConfig.ruby, "-I", File.join(root, "lib"), File.join(root, "test/integration/h2spec/run.rb"), "-o", "2"], err: [:child, :out], &:read)
    summary = output[/(\d+) tests, (\d+) passed, (\d+) skipped, (\d+) failed/]
    failed = output.scan(/^\s*× \d+: (.*)$/).flatten.uniq

    refute_nil summary, output
    assert_equal DEVIATIONS, failed.sort, output
    assert_equal "146 tests, 144 passed, 0 skipped, 2 failed", summary
  end
end
