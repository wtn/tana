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

  # A compiled program starts itself again and serves the app it set.
  def test_compiled_program_serves_its_linked_app
    command = Tana::CLI::Command

    assert_equal ["/opt/app/server"], command.program("/opt/app/server", true)
    assert_equal [RbConfig.ruby, "-I", File.expand_path("../lib", __dir__), "exe/tana"], command.program("exe/tana", false)

    app = ->(_request, response) { response.deliver("linked") }
    previous = Tana.app
    Tana.app = app
    assert_same app, command.load_app("no/such/file.rb", {}, true)
    assert_raises(LoadError) { command.load_app("no/such/file.rb", {}, false) }
    Tana.app = nil
    assert_raises(LoadError) { command.load_app("no/such/file.rb", {}, true) }
  ensure
    Tana.app = previous
  end

  def test_protocol_flags
    command = Tana::CLI::Command
    %w[--h1 --h1-websocket --h2 --h2c].each do |flag|
      assert_equal({ flag => "true", "--port" => "9292" }, command.parse([flag, "--port", "9292"]))
    end
    %w[--http1 --http1-websocket].each do |flag|
      assert_nil command.parse([flag, "true"])
      assert_nil command.parse([flag])
    end
  end

  def test_invalid_protocol_combinations
    [
      %w[serve app.rb --h2 --tls-cert cert --tls-key key --unix app.sock --port 9292],
      %w[serve app.rb --h2],
      %w[serve app.rb --h2c --tls-cert cert --tls-key key],
      %w[serve app.rb --h1 --h1-websocket],
      %w[health --port 9292 --h2c --h2],
      %w[health --port 9292 --h1 --h2],
      %w[health --unix app.sock --h1 --h2c],
      %w[tune app.rb --h2],
      %w[tune app.rb --h1 --h2c],
    ].each do |args|
      capture_io { assert_equal 2, Tana::CLI::Command.run(args, "tana"), args.join(" ") }
    end
  end

  def test_listener_ports
    command = Tana::CLI::Command
    assert_equal [["::1", "65535"]], command.addresses({ "--listen" => "[::1]:65535" }, "--listen")
    ["", "-1", "65536", "000000", "1x", " 80", "+1"].each do |port|
      capture_io { assert_nil command.addresses({ "--listen" => "host:#{port}" }, "--listen") }
    end
  end
end
