require "test_helper"
require "bundler"
require "open3"
require "tmpdir"
require "tana/version"

class TestPackage < Minitest::Test
  include TanaTest

  def command(*args)
    output, status = Open3.capture2e(@env, RbConfig.ruby, *args, chdir: @dir)
    assert_predicate status, :success?, output
    output.strip
  end

  def test_installed_gem
    rack = %w[rack rackup].flat_map do |name|
      Gem::Specification.find_by_name(name).full_require_paths.map { |path| "-I#{path}" }
    end
    Dir.mktmpdir("tana-package") do |dir|
      @dir = dir
      package = File.join(dir, "tana.gem")
      home = File.join(dir, "gems")
      @env = { "GEM_HOME" => home, "GEM_PATH" => home, "RUBYLIB" => nil }
      Bundler.with_unbundled_env do
        output, status = Open3.capture2e(RbConfig.ruby, "-S", "gem", "build", "tana.gemspec", "--output", package)
        assert_predicate status, :success?, output
        command("-S", "gem", "install", "--local", "--no-document", package)
        assert_equal Tana::VERSION, command("-rtana", "-e", "puts Tana::VERSION")
        assert_equal "Rackup::Handler::Tana", command(*rack, "-rrackup/handler", "-e", 'puts Rackup::Handler.get("tana")')
        check_commands(File.join(home, "bin/tana"))
      end
    end
  end

  def check_commands(exe)
    {
      "app.rb" => <<~APP,
        Tana.config.goaway_delay = 0.0
        Tana.app = ->(_request, response) { response.deliver("ok") }
      APP
      "config.ru" => <<~RU,
        Tana.config.goaway_delay = 0.0
        run ->(_env) { [200, { "content-type" => "text/plain" }, ["ok"]] }
      RU
    }.each_with_index do |(entry, source), idx|
      socket = File.join(@dir, "server-#{idx}.sock")
      log = File.join(@dir, "server-#{idx}.log")
      File.write(File.join(@dir, entry), source)
      pid = Process.spawn(@env, RbConfig.ruby, exe, "serve", entry, "--unix", socket, "--health-path", "/up",
                          chdir: @dir, out: log, err: [:child, :out])
      begin
        wait_until { File.socket?(socket) }
        command(exe, "health", "--unix", socket, "--timeout", "2")
      ensure
        Process.kill("TERM", pid)
        waiter = Process.detach(pid)
        Process.kill("KILL", pid) unless waiter.join(5)
        assert_predicate waiter.value, :success?, File.read(log)
      end
    end
  end
end
