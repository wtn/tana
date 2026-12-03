require "test_helper"
require "tmpdir"
require "fileutils"
require "stringio"
require "tana/cli/command"
require "tana/cli/tune"

class TestCLITune < Minitest::Test
  include TanaTest

  def setup
    @dir = Dir.mktmpdir("tana-tune-test")
  end

  def teardown
    FileUtils.remove_entry(@dir) if @dir && Dir.exist?(@dir)
  end

  def test_candidates_scale_with_cores_and_max_workers
    single = Tana::CLI::Tune.candidates(cores: 1, max_workers: 1)
    assert_equal [:threaded, :threaded, :reactor], single.map(&:mode)
    assert single.all? { |c| c.workers == 1 }

    quad = Tana::CLI::Tune.candidates(cores: 4, max_workers: 4)
    workers = quad.map(&:workers).uniq.sort
    assert_equal [1, 2, 4], workers
    assert quad.any? { |c| c.mode == :reactor && c.workers == 4 }
    assert quad.any? { |c| c.mode == :threaded && c.workers == 4 }
  end

  def test_recommend_respects_rss_budget_and_errors
    c1 = Tana::CLI::Tune::Candidate.new("threaded(t=4)", :threaded, 1, 4)
    c2 = Tana::CLI::Tune::Candidate.new("reactor", :reactor, 1, 0)
    c3 = Tana::CLI::Tune::Candidate.new("reactor(w=4)", :reactor, 4, 0)

    r1 = Tana::CLI::Tune::Result.new(c1, 1000, 0, 500.0, 2.0, 5.0, 40.0)
    r2 = Tana::CLI::Tune::Result.new(c2, 2000, 0, 1000.0, 1.0, 3.0, 55.0)
    r3 = Tana::CLI::Tune::Result.new(c3, 4000, 0, 2000.0, 0.8, 2.0, 220.0)

    assert_equal r3, Tana::CLI::Tune.recommend([r1, r2, r3], max_rss_mb: 0)
    assert_equal r2, Tana::CLI::Tune.recommend([r1, r2, r3], max_rss_mb: 100)

    # Error-free candidate beats faster candidate with errors.
    r3_err = Tana::CLI::Tune::Result.new(c3, 4000, 5, 2000.0, 0.8, 2.0, 90.0)
    assert_equal r2, Tana::CLI::Tune.recommend([r1, r2, r3_err], max_rss_mb: 0)
  end

  def test_config_snippet_formats_reactor_and_threaded
    reactor = Tana::CLI::Tune::Candidate.new("reactor(w=4)", :reactor, 4, 0)
    snippet = Tana::CLI::Tune.config_snippet(reactor, http1: true)
    assert_includes snippet, "config.mode = :reactor"
    assert_includes snippet, "config.workers = 4"
    assert_includes snippet, "config.http1 = true"
    refute_includes snippet, "max_threads"

    threaded = Tana::CLI::Tune::Candidate.new("threaded(t=16)", :threaded, 1, 16)
    snippet2 = Tana::CLI::Tune.config_snippet(threaded, http1: false)
    assert_includes snippet2, "config.mode = :threaded"
    assert_includes snippet2, "config.max_threads = 16"
    refute_includes snippet2, "config.workers"
    refute_includes snippet2, "config.http1"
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

  def test_cli_command_parses_tune_options
    opts = Tana::CLI::Command.parse([
      "--path", "/a", "--path", "/b",
      "--header", "Authorization: Bearer tok",
      "--concurrency", "32",
      "--duration", "2",
      "--http1",
      "--max-workers", "4",
      "--max-rss-mb", "512",
      "--write", "config/tana.rb",
    ])
    assert_equal "/a\n/b", opts["--path"]
    assert_equal "Authorization: Bearer tok", opts["--header"]
    assert_equal "32", opts["--concurrency"]
    assert_equal "2", opts["--duration"]
    assert_equal "true", opts["--http1"]
    assert_equal "4", opts["--max-workers"]
    assert_equal "512", opts["--max-rss-mb"]
    assert_equal "config/tana.rb", opts["--write"]
  end

  def test_no_recommendation_when_over_budget
    candidate = Tana::CLI::Tune.candidates.first
    result = Tana::CLI::Tune::Result.new(candidate, 100, 0, 50.0, 1.0, 2.0, 64.0)
    assert_nil Tana::CLI::Tune.recommend([result], max_rss_mb: 32)
  end

  def test_no_recommendation_when_candidates_have_errors
    candidate = Tana::CLI::Tune.candidates.first
    result = Tana::CLI::Tune::Result.new(candidate, 100, 10, 50.0, 1.0, 2.0, 64.0)
    assert_nil Tana::CLI::Tune.recommend([result])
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

  def test_recommend_excludes_unmeasured_rss_under_budget_and_tree_rss_returns_nil_for_missing_pid
    candidate = Tana::CLI::Tune.candidates.first
    unmeasured = Tana::CLI::Tune::Result.new(candidate, 100, 0, 500.0, 1.0, 2.0, nil)
    measured = Tana::CLI::Tune::Result.new(candidate, 100, 0, 200.0, 1.0, 2.0, 40.0)

    assert_nil Tana::CLI::Tune.recommend([unmeasured], max_rss_mb: 64)
    assert_equal measured, Tana::CLI::Tune.recommend([unmeasured, measured], max_rss_mb: 64)
    assert_equal unmeasured, Tana::CLI::Tune.recommend([unmeasured, measured], max_rss_mb: 0)
    assert_nil Tana::CLI::Tune.tree_rss_mb(999_999_999)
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
end
