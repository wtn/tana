require "test_helper"
require "tmpdir"
require "fileutils"
require "stringio"
require "tana/cli/command"
require "tana/cli/tune"

class TestTuneWorkloads < Minitest::Test
  include TanaTest

  def setup
    @dir = Dir.mktmpdir("tana-tune-test")
  end

  def teardown
    FileUtils.remove_entry(@dir) if @dir && Dir.exist?(@dir)
  end

  def test_tune_runs_end_to_end_on_native_app_h2_and_h1_and_writes_config
    app_file = File.join(@dir, "app.rb")
    File.write(app_file, <<~RUBY)
      class TuneDemoApp
        def call(request, response)
          hdr = request["x-tune"] || ""
          response["content-type"] = "text/plain"
          response.deliver("ok:\#{request.path}:\#{hdr}")
        end
      end
      Tana.app = TuneDemoApp.new
    RUBY

    out = StringIO.new
    config_out = File.join(@dir, "tana.rb")
    status = Tana::CLI::Tune.run(
      app_file,
      paths: ["/health", "/ping"],
      headers: [["x-tune", "yes"]],
      concurrency: 4,
      duration: 0.2,
      http1: false,
      max_workers: 1,
      max_rss_mb: 0,
      write_path: config_out,
      output: out,
    )
    assert_equal 0, status
    report = out.string
    assert_includes report, "threaded(t=4)"
    assert_includes report, "reactor"
    assert_includes report, "Recommended config"
    assert File.exist?(config_out)
    written = File.read(config_out)
    assert_includes written, "Tana.configure do |config|"

    # Also test HTTP/1.1 mode via CLI::Command.run
    h1_out = StringIO.new
    status_h1 = Tana::CLI::Tune.run(
      app_file,
      paths: ["/"],
      headers: [],
      concurrency: 4,
      duration: 0.2,
      http1: true,
      max_workers: 2,
      max_rss_mb: 0,
      write_path: nil,
      output: h1_out,
    )
    assert_equal 0, status_h1
    assert_includes h1_out.string, "reactor(w=2)"
  end

  def test_tune_respects_yjit_options_in_candidates
    skip "Ruby without YJIT" unless defined?(RubyVM::YJIT)

    file = File.join(@dir, "tune.rb")
    result = File.join(@dir, "yjit")
    File.write(file, <<~RUBY)
      File.open(#{result.inspect}, "a") { |f| f.puts RubyVM::YJIT.enabled? }
      Tana.app = ->(_request, response) { response.deliver("OK") }
    RUBY
    root = File.expand_path("../..", __dir__)
    args = [
      RbConfig.ruby, "-I", File.join(root, "lib"), File.join(root, "exe/tana"),
      "tune", file, "--duration", "0.05", "--max-workers", "1",
    ]
    [
      [[], nil, "true"],
      [["--no-yjit"], nil, "false"],
      [[], "--disable-yjit", "false"],
    ].each do |flags, opt, expected|
      File.write(result, "")
      env = { "RUBY_YJIT_ENABLE" => nil, "RUBYOPT" => opt }
      assert system(env, *args, *flags, out: File::NULL)
      assert_equal [expected], File.readlines(result, chomp: true).uniq
    end
  end

  def test_failed_workload_preserves_existing_config
    file = File.join(@dir, "app.rb")
    File.write(file, <<~RUBY)
      Tana.app = lambda do |req, res|
        res.status = 404 if req.path == "/missing"
        res.deliver("body")
      end
    RUBY
    path = File.join(@dir, "tana.rb")
    File.write(path, "Tana.config.max_threads = 8\n")
    status = Tana::CLI::Tune.run(
      file,
      paths: ["/", "/missing"],
      concurrency: 1,
      duration: 0.1,
      max_workers: 1,
      write_path: path,
      output: StringIO.new,
    )
    assert_equal "Tana.config.max_threads = 8\n", File.read(path)
    refute_equal 0, status
  end

  def test_candidates_serve_assets_from_default_config
    FileUtils.mkdir_p(File.join(@dir, "config"))
    FileUtils.mkdir_p(File.join(@dir, "public"))
    File.write(File.join(@dir, "config/tana.rb"), "Tana.config.public_dir = \"public\"\n")
    File.write(File.join(@dir, "public/app.js"), "console.log(1)")
    File.write(File.join(@dir, "app.rb"), 'Tana.app = ->(_req, res) { res.status = 404; res.finish }')
    output = StringIO.new
    status = Dir.chdir(@dir) do
      Tana::CLI::Tune.run(
        "app.rb",
        paths: ["/app.js"],
        concurrency: 1,
        duration: 0.1,
        max_workers: 1,
        output: output,
      )
    end
    assert_equal 0, status, output.string
  end

  def test_single_worker_uses_app_static_wrapper
    File.write(File.join(@dir, "app.js"), "console.log(1)")
    file = File.join(@dir, "app.rb")
    File.write(file, <<~RUBY)
      Tana.config.public_dir = __dir__
      Tana.app = ->(_req, res) { res.status = 404; res.finish }
    RUBY
    result = Tana::CLI::Tune.measure_candidate(
      file,
      Tana::CLI::Tune.candidates.first,
      paths: ["/app.js"],
      headers: [],
      concurrency: 1,
      duration: 0.1,
      http1: false,
      lint: false,
    )
    assert_equal 0, result.errors
    assert_operator result.requests, :>, 0
  end

  def test_slow_handler_rps_uses_actual_elapsed_time
    file = File.join(@dir, "slow.rb")
    File.write(file, <<~RUBY)
      Tana.app = lambda do |_req, res|
        sleep(0.15)
        res.deliver("slow")
      end
    RUBY
    result = Tana::CLI::Tune.measure_candidate(
      file,
      Tana::CLI::Tune.candidates.first,
      paths: ["/"],
      headers: [],
      concurrency: 1,
      duration: 0.05,
      http1: false,
      lint: false,
    )
    assert_equal 0, result.errors
    assert_operator result.requests, :>=, 1
    assert_operator result.rps, :<, 10.0, "expected elapsed-time RPS (~6 req/s), got #{result.rps}"
  end

  def test_write_refuses_to_overwrite_existing_handwritten_config_but_updates_generated_file
    file = File.join(@dir, "app.rb")
    File.write(file, 'Tana.app = ->(_req, res) { res.deliver("ok") }')
    existing = File.join(@dir, "tana.rb")
    original = "Tana.configure { |c| c.public_dir = 'public' }\n"
    File.write(existing, original)

    out = StringIO.new
    status = Tana::CLI::Tune.run(
      file,
      paths: ["/"],
      concurrency: 1,
      duration: 0.1,
      max_workers: 1,
      write_path: existing,
      output: out,
    )
    assert_equal 1, status
    assert_equal original, File.read(existing)
    assert_includes out.string, "Refusing to overwrite existing config"

    generated = File.join(@dir, "tana.tune.rb")
    out2 = StringIO.new
    status2 = Tana::CLI::Tune.run(
      file,
      paths: ["/"],
      concurrency: 1,
      duration: 0.1,
      max_workers: 1,
      write_path: generated,
      output: out2,
    )
    assert_equal 0, status2, out2.string
    assert File.read(generated).start_with?(Tana::CLI::Tune::GENERATED_HEADER)

    # Re-running against the generated file succeeds.
    out3 = StringIO.new
    status3 = Tana::CLI::Tune.run(
      file,
      paths: ["/"],
      concurrency: 1,
      duration: 0.1,
      max_workers: 1,
      write_path: generated,
      output: out3,
    )
    assert_equal 0, status3, out3.string
  end

  def test_http1_client_skips_103_early_hints_on_keep_alive
    file = File.join(@dir, "early_hints.rb")
    File.write(file, <<~RUBY)
      hints = Tana::Fields.new(Tana::HTTP2::HPACK::Block.new)
      hints.add("link", "</app.css>; rel=preload; as=style")
      Tana.app = lambda do |_req, res|
        res.informational(103, hints)
        res["content-type"] = "text/plain"
        res.deliver("ok")
      end
    RUBY
    result = Tana::CLI::Tune.measure_candidate(
      file,
      Tana::CLI::Tune.candidates.first,
      paths: ["/"],
      headers: [],
      concurrency: 2,
      duration: 0.15,
      http1: true,
      lint: false,
    )
    assert_equal 0, result.errors
    assert_operator result.requests, :>, 0
  end

  def test_tune_repeated_runs_reports_variance_and_enforces_p99_and_samples
    file = File.join(@dir, "app.rb")
    File.write(file, 'Tana.app = ->(_req, res) { res.deliver("ok") }')

    out = StringIO.new
    status = Tana::CLI::Tune.run(
      file,
      paths: ["/"],
      concurrency: 2,
      duration: 0.1,
      runs: 2,
      max_workers: 1,
      max_p99_ms: 500.0,
      min_samples: 5,
      output: out,
    )
    assert_equal 0, status, out.string
    assert_includes out.string, "runs=2"
    assert_includes out.string, "cv%"
    assert_includes out.string, "samples"
    assert_includes out.string, "CV "

    # Impossible p99 cap fails cleanly with constraint summary.
    fail_out = StringIO.new
    fail_status = Tana::CLI::Tune.run(
      file,
      paths: ["/"],
      concurrency: 1,
      duration: 0.05,
      max_workers: 1,
      max_p99_ms: 0.0001,
      min_samples: 999_999_999,
      output: fail_out,
    )
    assert_equal 1, fail_status
    assert_includes fail_out.string, "p99 <= 0.0001 ms"
    assert_includes fail_out.string, ">= 999999999 samples"
  end

  def test_tune_fails_fast_on_nonexistent_app_file
    root = File.expand_path("../..", __dir__)
    rd, wr = IO.pipe
    pid = fork do
      rd.close
      $stdout.reopen(File::NULL, "w")
      $stderr.reopen(wr)
      wr.close
      code = Tana::CLI::Command.run(
        ["tune", "/nonexistent/tana_missing_app.ru", "--duration", "0.05", "--warmup", "0.01"],
        File.join(root, "exe/tana"),
      )
      exit!(code.is_a?(Integer) ? code : 1)
    rescue SystemExit => e
      exit!(e.status)
    rescue Exception => e
      $stderr.write("#{e.class}: #{e.message}\n")
      exit!(99)
    end
    wr.close
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 1.5
    status = nil
    while Process.clock_gettime(Process::CLOCK_MONOTONIC) < deadline
      _, st = Process.waitpid2(pid, Process::WNOHANG)
      if st
        status = st
        break
      end
      sleep(0.01)
    end
    if status.nil?
      Process.kill("KILL", pid)
      Process.waitpid2(pid)
      rd.close
      flunk "tana tune benchmarked every candidate instead of failing fast on missing app file"
    end
    err = rd.read
    rd.close
    assert_includes [1, 2], status.exitstatus
    assert_match(/no such file|not found|cannot load/i, err, "tana tune hid missing app file error: #{err.inspect}")
  end
end
