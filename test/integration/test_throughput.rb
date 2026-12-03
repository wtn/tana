require "test_helper"
require "tmpdir"
require "json"
require "open3"
require "rbconfig"

class TestThroughput < Minitest::Test
  ROOT = File.expand_path("../..", __dir__)

  def benchmark_server(kind, *flags)
    Dir.mktmpdir("tana-load", "/tmp") do |dir|
      report = File.join(dir, "report.json")
      output, status = Open3.capture2e(
        RbConfig.ruby, "-Ilib", "bench/throughput.rb", kind, "0.2", "--paths", "/small", "--concurrency", "2",
        "--h2-mode", "both", "--handshakes", "3", "--json", report, *flags, chdir: ROOT,
      )
      assert_predicate status, :success?, output
      data = JSON.parse(File.read(report))
      assert_equal "tcp", data.dig("metadata", "transport")
      assert_equal %w[multi single], data.fetch("results").map { |row| row["h2_mode"] }
      data.fetch("results").each do |row|
        assert_operator row["requests"], :>, 0
        assert_equal 0, row["errors"]
      end
      data
    end
  end

  def test_cleartext_over_tcp
    data = benchmark_server("tana", "--tcp")
    assert_nil data["handshakes"]
    assert_equal 3, data.dig("fresh_connections", "count")
    assert_equal 0, data.dig("fresh_connections", "errors")
  end

  # A run against its own report passes with a wide tolerance. Against
  # a baseline with 1000 times the rate, the run exits 1 and lists the rows.
  def test_baseline_comparison
    Dir.mktmpdir("tana-baseline", "/tmp") do |dir|
      data = benchmark_server("tana", "--tcp")
      same = File.join(dir, "same.json")
      File.write(same, JSON.generate(data))
      command = [
        RbConfig.ruby, "-Ilib", "bench/throughput.rb", "tana", "0.2", "--paths", "/small", "--concurrency", "2",
        "--h2-mode", "both", "--handshakes", "3", "--tcp", "--warmup", "0.1",
      ]
      output, status = Open3.capture2e(*command, "--baseline", same, "--tolerance", "95", chdir: ROOT)
      assert_predicate status, :success?, output
      assert_includes output, "no regression against"

      data["results"].each { |row| row["rps"] *= 1000 }
      faster = File.join(dir, "faster.json")
      File.write(faster, JSON.generate(data))
      output, status = Open3.capture2e(*command, "--baseline", faster, chdir: ROOT)
      assert_equal 1, status.exitstatus, output
      assert_equal 2, output.scan("req/s is below").length, output
    end
  end

  def test_external_server_with_tls
    binary = ENV["TANA_THROUGHPUT_BINARY"]
    skip "set TANA_THROUGHPUT_BINARY to the compiled bench/throughput_server.rb" unless binary

    data = benchmark_server(binary, "--tls")
    assert_equal 3, data.dig("handshakes", "count")
    assert_equal 0, data.dig("handshakes", "errors")
  end
end
