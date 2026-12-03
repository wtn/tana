require "test_helper"
require "open3"
require "tana/cli/command"

class TestEntrypoint < Minitest::Test
  def test_native_server_from_fresh_ruby
    code = 'require "tana"; Tana::Server.new(->(*) {}, Tana.config)'
    output, status = Open3.capture2e(RbConfig.ruby, "-Ilib", "-e", code)
    assert status.success?, output
  end

  def test_gem_includes_runtime_sources
    spec = Gem::Specification.load("tana.gemspec")
    assert_empty Dir["lib/**/*.rb"] - spec.files
    assert_empty spec.files.reject { |path| File.file?(path) }
  end

  def test_listener_ports
    command = Tana::CLI::Command
    assert_equal [["::1", "65535"]], command.addresses({ "--listen" => "[::1]:65535" }, "--listen")
    ["", "-1", "65536", "000000", "1x", " 80", "+1"].each do |port|
      capture_io { assert_nil command.addresses({ "--listen" => "host:#{port}" }, "--listen") }
    end
  end
end
