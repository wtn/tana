require "test_helper"
require "tmpdir"
require "fileutils"
require "stringio"
require "tana/cli/command"
require "tana/cli/tune"

class TestCLITune < Minitest::Test
  include TanaTest

  def test_http1_client_consumes_chunked_trailers_before_reuse
    Dir.mktmpdir("tana-chunked") do |dir|
      path = File.join(dir, "app.sock")
      UNIXServer.open(path) do |listener|
        client = Tana::CLI::Tune::HTTP1Client.new(path)
        peer = listener.accept
        peer.timeout = 3
        worker = Thread.new do
          first = peer.gets("\r\n\r\n")
          peer.write("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n")
          4.times { peer.write("10000\r\n", "x" * 65_536, "\r\n") }
          peer.write("0\r\nx-end: yes\r\n\r\n")
          second = peer.gets("\r\n\r\n")
          peer.write("HTTP/1.1 204 No Content\r\nContent-Length: 0\r\n\r\n")
          [first, second]
        end
        assert_equal 200, client.request("/first", [])
        assert_equal 204, client.request("/second", [])
        first, second = worker.value
        assert_match(/GET \/first /, first)
        assert_match(/GET \/second /, second)
      ensure
        client&.close
        peer&.close
        worker&.join(3)
      end
    end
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
    assert_includes snippet, "config.protocol = :h1"
    refute_includes snippet, "max_threads"

    threaded = Tana::CLI::Tune::Candidate.new("threaded(t=16)", :threaded, 1, 16)
    snippet2 = Tana::CLI::Tune.config_snippet(threaded, http1: false)
    assert_includes snippet2, "config.mode = :threaded"
    assert_includes snippet2, "config.max_threads = 16"
    refute_includes snippet2, "config.workers"
    refute_includes snippet2, "config.protocol"
  end

  def test_cli_command_parses_tune_options
    opts = Tana::CLI::Command.parse([
      "--path", "/a", "--path", "/b",
      "--header", "Authorization: Bearer tok",
      "--concurrency", "32",
      "--duration", "2",
      "--h1",
      "--max-workers", "4",
      "--max-rss-mb", "512",
      "--write", "config/tana.rb",
    ])
    assert_equal "/a\n/b", opts["--path"]
    assert_equal "Authorization: Bearer tok", opts["--header"]
    assert_equal "32", opts["--concurrency"]
    assert_equal "2", opts["--duration"]
    assert_equal "true", opts["--h1"]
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

  def test_recommend_excludes_unmeasured_rss_under_budget_and_tree_rss_returns_nil_for_missing_pid
    candidate = Tana::CLI::Tune.candidates.first
    unmeasured = Tana::CLI::Tune::Result.new(candidate, 100, 0, 500.0, 1.0, 2.0, nil)
    measured = Tana::CLI::Tune::Result.new(candidate, 100, 0, 200.0, 1.0, 2.0, 40.0)

    assert_nil Tana::CLI::Tune.recommend([unmeasured], max_rss_mb: 64)
    assert_equal measured, Tana::CLI::Tune.recommend([unmeasured, measured], max_rss_mb: 64)
    assert_equal unmeasured, Tana::CLI::Tune.recommend([unmeasured, measured], max_rss_mb: 0)
    assert_nil Tana::CLI::Tune.tree_rss_mb(999_999_999)
  end

  def test_recommend_enforces_max_p99_ms_and_min_samples
    c1 = Tana::CLI::Tune::Candidate.new("threaded(t=4)", :threaded, 1, 4)
    c2 = Tana::CLI::Tune::Candidate.new("reactor", :reactor, 1, 0)
    c3 = Tana::CLI::Tune::Candidate.new("reactor(w=4)", :reactor, 4, 0)

    r1 = Tana::CLI::Tune::Result.new(c1, 50, 0, 300.0, 0.5, 1.5, 40.0)
    r2 = Tana::CLI::Tune::Result.new(c2, 500, 0, 1000.0, 1.0, 4.0, 55.0)
    r3 = Tana::CLI::Tune::Result.new(c3, 1000, 0, 2500.0, 2.0, 12.0, 90.0)

    # r3 has highest throughput, but max_p99_ms excludes it before ranking.
    assert_equal r3, Tana::CLI::Tune.recommend([r1, r2, r3])
    assert_equal r2, Tana::CLI::Tune.recommend([r1, r2, r3], max_p99_ms: 5.0)
    assert_nil Tana::CLI::Tune.recommend([r1, r2, r3], max_p99_ms: 1.0)

    # min_samples excludes r1 even under tight p99 cap.
    assert_equal r1, Tana::CLI::Tune.recommend([r1, r2, r3], max_p99_ms: 2.0)
    assert_nil Tana::CLI::Tune.recommend([r1, r2, r3], max_p99_ms: 2.0, min_samples: 100)
    assert_equal r2, Tana::CLI::Tune.recommend([r1, r2, r3], max_p99_ms: 5.0, min_samples: 100)
  end

  def test_median_cv_and_footprint_helpers
    assert_equal 0.0, Tana::CLI::Tune.median([])
    assert_equal 20.0, Tana::CLI::Tune.median([30.0, 10.0, 20.0])
    assert_equal 25.0, Tana::CLI::Tune.median([10.0, 20.0, 30.0, 40.0])

    assert_nil Tana::CLI::Tune.coefficient_of_variation([100.0])
    assert_equal 0.0, Tana::CLI::Tune.coefficient_of_variation([100.0, 100.0, 100.0])
    cv = Tana::CLI::Tune.coefficient_of_variation([90.0, 100.0, 110.0])
    assert_in_delta 10.0, cv, 0.01

    assert_in_delta 12.5, Tana::CLI::Tune.parse_size_mb("12.5M"), 0.001
    assert_in_delta 0.5, Tana::CLI::Tune.parse_size_mb("512K"), 0.001
    assert_in_delta 2048.0, Tana::CLI::Tune.parse_size_mb("2G"), 0.001
    assert_nil Tana::CLI::Tune.parse_size_mb("")

    assert_nil Tana::CLI::Tune.tree_footprint_mb(999_999_999)
    fp = Tana::CLI::Tune.tree_footprint_mb(Process.pid)
    assert_operator fp, :>, 0.0 unless fp.nil?
  end

  def test_cli_command_parses_and_validates_new_tune_options
    opts = Tana::CLI::Command.parse([
      "--runs", "3",
      "--max-p99-ms", "15.5",
      "--min-samples", "200",
    ])
    assert_equal "3", opts["--runs"]
    assert_equal "15.5", opts["--max-p99-ms"]
    assert_equal "200", opts["--min-samples"]

    old_stderr = $stderr
    begin
      $stderr = StringIO.new
      assert_equal 2, Tana::CLI::Command.run(["tune", "app.rb", "--runs", "0"], "tana")
      assert_equal 2, Tana::CLI::Command.run(["tune", "app.rb", "--max-p99-ms", "-1"], "tana")
      assert_equal 2, Tana::CLI::Command.run(["tune", "app.rb", "--min-samples", "-5"], "tana")
    ensure
      $stderr = old_stderr
    end
  end
end
