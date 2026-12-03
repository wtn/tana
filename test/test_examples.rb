require "test_helper"
require "open3"
require "tmpdir"
require "yaml"
require "rack"
require "tana/rack"
require "tana/cli/launch"
require "tana/testing/transport"

# The app files of examples/. The proxy configs of examples/ are run
# by test/integration/test_server_proxies.rb.
class TestExamples < Minitest::Test
  include TanaTest

  EXAMPLES = File.expand_path("../examples", __dir__)

  def test_native_app
    threads = Tana.config.max_threads
    previous = Tana.app
    load File.join(EXAMPLES, "app.rb")
    transport = Tana::Testing.call(Tana.app, "GET", "/", [[":authority", "example.test"]])

    assert_equal [200, "hello from example.test\n"], [transport.status, transport.body]
    assert_equal 404, Tana::Testing.call(Tana.app, "GET", "/other").status
    assert_equal 8, Tana.config.max_threads
  ensure
    Tana.app = previous
    Tana.config.max_threads = threads
  end

  def test_rack_config
    app = Rack::Builder.parse_file(File.join(EXAMPLES, "config.ru"))
    app = app[0] if app.is_a?(Array)
    transport = Tana::Testing.call(Tana::Rack::Adapter.new(Rack::Lint.new(app)), "GET", "/", [[":authority", "example.test"]])

    assert_equal [200, "hello from example.test\n"], [transport.status, transport.body]
  end

  def test_systemd_unit_has_sandboxing_directives
    unit = File.read(File.join(EXAMPLES, "tana.service"))
    %w[NoNewPrivileges=yes PrivateTmp=yes ProtectSystem=strict ProtectHome=yes UMask=0077].each do |directive|
      assert_includes unit, directive, "examples/tana.service is missing #{directive}"
    end
  end

  def test_ci_selects_the_highest_matching_spinel_version
    ci_path = File.expand_path("../.github/workflows/ci.yml", __dir__)
    job = YAML.load_file(ci_path, aliases: true).fetch("jobs").fetch("branches")
    discover = job.fetch("steps").find { |step| step["id"] == "discover" }
    Dir.mktmpdir do |dir|
      git = File.join(dir, "git")
      File.write(git, <<~SH)
        #!/bin/sh
        case "$*" in
          *ruby/ruby.git*) printf 'abc\\trefs/heads/ruby_4_0\\n' ;;
          *matz/spinel.git*) printf 'abc\\trefs/tags/%s\\n' $TAGS ;;
          *) exit 1 ;;
        esac
      SH
      File.chmod(0o755, git)
      output = File.join(dir, "output")
      env = { "PATH" => dir, "GITHUB_OUTPUT" => output }
      {
        "2026.12.22 2026.12.21 zzz" => "2026.12.22",
        "2026.12.22.1 2026.12.22 zzz" => "2026.12.22.1",
        "2026.12.22.10 2026.12.22.9 zzz" => "2026.12.22.10",
        "2026.12.22.10 2026.12.23 zzz" => "2026.12.23",
      }.each do |tags, tag|
        env["TAGS"] = tags
        File.write(output, "")
        _, error, status = Open3.capture3(env, RbConfig.ruby, "-e", discover.fetch("run"))
        assert status.success?, error
        assert_includes File.readlines(output, chomp: true), "spinel=#{tag}"
      end
      env["TAGS"] = "next preview"
      _, error, status = Open3.capture3(env, RbConfig.ruby, "-e", discover.fetch("run"))
      refute status.success?
      assert_includes error, "No matching Spinel tags"
    end
  end

  def test_systemd_socket_unit_and_service_notify_access
    socket_unit = File.join(EXAMPLES, "tana.socket")
    assert File.exist?(socket_unit), "examples/tana.socket is missing for shared UNIX socket activation"
    socket_text = File.read(socket_unit)
    assert_includes socket_text, "ListenStream=/run/tana/tana.sock"
    assert_includes socket_text, "SocketMode=0660"

    service_text = File.read(File.join(EXAMPLES, "tana.service"))
    assert_includes service_text, "NotifyAccess=all", "examples/tana.service is missing NotifyAccess=all for SIGUSR2 re-exec"
  end

  def test_nginx_host_fallback_and_conditional_upgrade
    nginx_text = File.read(File.join(EXAMPLES, "nginx.conf"))
    refute_includes nginx_text, "proxy_set_header Host $http_host;", "nginx.conf passes empty $http_host on HTTP/1.0 requests"
    refute_includes nginx_text, 'proxy_set_header Connection "upgrade";', "nginx.conf hardcodes Connection upgrade when $http_upgrade is empty"
  end

  def test_ci_runs_cli_fuzz_and_isolated_without_forcing_io_event
    ci_path = File.expand_path("../.github/workflows/ci.yml", __dir__)
    yaml = YAML.load_file(ci_path, aliases: true)
    ubuntu_step = yaml.fetch("jobs").fetch("ruby").fetch("steps").find { |s| s["run"]&.include?("test:isolated") }
    refute_nil ubuntu_step
    script = ubuntu_step.fetch("run")
    loop_end = script.index("done")
    isolated_pos = script.index("test:isolated")
    ran_pure_ruby = (loop_end && isolated_pos && isolated_pos < loop_end) ||
      script.byteslice(loop_end || 0, script.bytesize - (loop_end || 0)).include?("unset BUNDLE_WITH")
    assert ran_pure_ruby, "CI only runs test:cli, test:fuzz, and test:isolated with BUNDLE_WITH=io_event exported"
  end
end
