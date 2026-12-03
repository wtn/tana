require "test_helper"
require "json"
require "open3"
require "rbconfig"
require "socket"
require "timeout"
require "tmpdir"

class TestSoak < Minitest::Test
  def soak(*options, env: {})
    Dir.mktmpdir("soak-report") do |dir|
      report = File.join(dir, "report.json")
      output, status = Open3.capture2e(
        env, RbConfig.ruby, File.expand_path("../../bench/soak.rb", __dir__),
        *options, "--report", report,
      )
      assert status.success?, output
      data = JSON.parse(File.read(report))
      assert_operator data.dig("counts", "upload", "abandoned"), :>, 0
      assert_equal data.dig("options", "workers"), data.dig("final", "workers_reporting")
      assert_kind_of Integer, data.dig("final", "refused_handshakes")
      assert_equal 0, data.dig("final", "client_threads")
      assert_equal 0, data.dig("final", "connections_active")
      if options.include?("--reactor")
        assert_equal 0, data.dig("final", "requests_active")
        assert_equal data.dig("baseline", "fibers_active"), data.dig("final", "fibers_active")
      else
        assert_kind_of Integer, data.dig("final", "pool_rejected_total")
        assert_equal 0, data.dig("final", "pool_queued")
      end
      assert_empty data.dig("final", "worker_temp_files")
      data.fetch("samples").each do |entry|
        files = entry.fetch("worker_temp_files").values
        assert_equal entry.fetch("temp_files"), files.sum { |row| row.fetch("count") }
        assert_equal entry.fetch("temp_bytes"), files.sum { |row| row.fetch("bytes") }
      end
      assert_equal 0, data.dig("final", "body_buffered_bytes")
      assert_equal 0, data.dig("final", "body_spooled_bytes")
      assert_equal [0] * data.dig("options", "workers"), data.dig("final", "worker_body_buffered_bytes").values
      data
    end
  end

  def test_abandoned_uploads_release_connections_without_worker_exit
    data = soak("--duration", "5", "--max-requests", "0", "--skip", "saturate,rolling_restart,reexec,rotate_certificate")
    assert_operator data.dig("counts", "disconnect", "cancelled_upload"), :>, 0
    assert_empty data.fetch("operations")
    assert_equal 0, data.fetch("replacements")
  end

  def test_reactor_recovers_after_saturation
    data = soak("--reactor", "--duration", "6", "--workers", "1", "--skip", "rotate_certificate")
    assert_operator data.dig("baseline", "fibers_active"), :>, 0
    assert_equal ["saturate"], data.fetch("operations").map { |op| op.fetch("name") }
  end

  def test_single_process
    data = soak("--duration", "5", "--workers", "1", "--skip", "saturate,rotate_certificate")
    assert_equal 1, data.dig("final", "worker_rss_kb").size
    assert_equal 0, data.dig("final", "temp_bytes")
    assert_empty data.fetch("operations")
  end

  def test_compiled_server
    binary = ENV["TANA_SOAK_BINARY"]
    skip "set TANA_SOAK_BINARY to the compiled bench/soak_server.rb" unless binary

    data = soak("--duration", "8", "--workers", "1", "--binary", binary)
    assert_equal 0, data.dig("cold", "connections_active")
    assert_equal 0, data.dig("baseline", "connections_active")
    assert_equal ["saturate"], data.fetch("operations").map { |op| op.fetch("name") }
  end

  def test_compiled_public_prefix
    program = ENV["TANA_SOAK_CLI"]
    skip "set TANA_SOAK_CLI to the compiled bench/soak_cli.rb" unless program

    Dir.mktmpdir("public") do |dir|
      socket = File.join(dir, "server.sock")
      Dir.mkdir(File.join(dir, "assets"))
      asset = (0..255).to_a.pack("C*") * 512
      File.binwrite(File.join(dir, "assets", "probe.bin"), asset)
      File.write(File.join(dir, "slow"), "static")
      pid = Process.spawn(
        program, "serve", File.expand_path("../../bench/soak_app.rb", __dir__),
        "--unix", socket, "--h1", "--public", dir, "--public-prefix", "/assets/",
      )
      Timeout.timeout(10) do
        until File.socket?(socket)
          if Process.waitpid(pid, Process::WNOHANG)
            pid = nil
            flunk "compiled server exited during startup"
          end
          sleep 0.02
        end
        UNIXSocket.open(socket) do |client|
          [
            ["/slow", "", 200, "slow"],
            ["/assets/probe.bin", "", 200, asset],
            ["/assets/probe.bin", "Range: bytes=123-70000\r\n", 206, asset.byteslice(123..70000)],
            ["/assets/probe.bin", "Range: bytes=0-0\r\n", 206, asset.byteslice(0, 1)],
          ].each do |path, range, status, expected|
            client.write("GET #{path} HTTP/1.1\r\nHost: localhost\r\n#{range}\r\n")
            head = client.gets("\r\n\r\n")
            assert_match(/\AHTTP\/1\.1 #{status} /, head)
            assert_match(/\r\ncontent-length: #{expected.bytesize}\r\n/i, head)
            assert_equal expected, client.read(expected.bytesize)
          end
        end
      end
    ensure
      if pid
        Process.kill("TERM", pid)
        Process.wait(pid)
      end
    end
  end

  # One scheduler helper per worker keeps the descriptor count of a
  # worker equal before and after the traffic.
  def test_compiled_cluster_recovers_after_live_operations
    program = ENV["TANA_SOAK_CLI"]
    skip "set TANA_SOAK_CLI to the compiled bench/soak_cli.rb" unless program

    data = soak("--duration", "15", "--cli", program, env: { "SPINEL_WORKERS" => "1" })
    baseline = data.fetch("baseline").fetch("supervisor_fds")
    assert_operator baseline, :>, 0
    assert_equal baseline, data.fetch("final").fetch("supervisor_fds")
    assert_operator data.fetch("replacements"), :>, 0
    operations = data.fetch("operations").map { |op| op.fetch("name") }
    assert_equal %w[rolling_restart rotate_certificate saturate reexec rotate_certificate], operations
  end

  # The low request limit lets a worker of a slow host reach the limit
  # between the restarts.
  def test_cluster_recovers_after_live_operations
    data = soak("--duration", "12", "--max-requests", "400")
    assert_operator data.fetch("replacements"), :>, 0
    operations = data.fetch("operations").map { |op| op.fetch("name") }
    assert_equal %w[rolling_restart rotate_certificate saturate reexec rotate_certificate], operations
  end
end
