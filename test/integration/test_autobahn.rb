require "test_helper"
require "rbconfig"

# Autobahn Testsuite (RFC 6455 + RFC 7692 permessage-deflate) against Tana's
# threaded and reactor HTTP/1.1 WebSocket servers. Skipped when neither podman
# nor docker is available.
class TestAutobahn < Minitest::Test
  def test_autobahn
    runtime = %w[podman docker].find { |cmd| system(cmd, "--version", out: File::NULL, err: File::NULL) }
    skip "podman or docker is required to run Autobahn" if runtime.nil?

    root = File.expand_path("../..", __dir__)
    output = IO.popen(
      [RbConfig.ruby, "-I", File.join(root, "lib"), File.join(root, "test/integration/autobahn/run.rb")],
      err: [:child, :out],
      &:read
    )
    assert $?.success?, output
    assert_includes output, "tana-threaded:"
    assert_includes output, "tana-reactor:"
  end
end
