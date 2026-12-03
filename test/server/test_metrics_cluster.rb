require "test_helper"
require "support/expected_stderr"
require "json"
require "socket"
require "tmpdir"
require "tana/client"
require "tana/server"
require "tana/server/http1"
require "tana/server/metrics"
require "tana/server/reactor"
require "tana/server/cluster"

# Latency histograms in Tana::Server::Counters and the metrics
# endpoint, and the sums over the workers of a cluster.
class TestMetricsCluster < Minitest::Test
  include TanaTest
  include WorkerDiagnostics

  Counters = Tana::Server::Counters
  Metrics = Tana::Server::Metrics

  def setup
    @dir = Dir.mktmpdir("tana-metrics-test")
    @socket = File.join(@dir, "cluster.sock")
    @state = File.join(@dir, "state")
  end

  def teardown
    FileUtils.remove_entry(@dir) if @dir && Dir.exist?(@dir)
  end

  def test_histogram_buckets_and_sums
    counters = Counters.new
    counters.observe(0.0005, 0.0, 1)
    counters.observe(0.003, 0.002, 2)
    counters.observe(12.0, 0.0, 3)
    histograms = counters.histograms

    assert_equal Counters::HISTOGRAM_SIZE, histograms.length
    assert_equal 1, histograms[Counters::DURATION_AT + 0]
    assert_equal 1, histograms[Counters::DURATION_AT + 2]
    assert_equal 1, histograms[Counters::DURATION_AT + Counters::BUCKETS - 1], "+Inf"
    assert_equal 12_003_500, histograms[Counters::DURATION_SUM]
    assert_equal 2, histograms[Counters::QUEUE_AT + 0]
    assert_equal 1, histograms[Counters::QUEUE_AT + 1]
    assert_equal 2_000, histograms[Counters::QUEUE_SUM]
    assert_equal [0, 0, 13], [Counters.bucket(0), Counters.bucket(1_000), Counters.bucket(10_000_001)]
  end

  def test_prometheus_and_json_histograms
    counters = Counters.new
    counters.observe(0.0005, 0.0)
    counters.observe(0.003, 0.0)
    text = Metrics.prometheus({ "requests_total" => 2 }, {}, counters.histograms)

    assert_includes text, "# TYPE tana_request_duration_seconds histogram\n"
    assert_includes text, "tana_request_duration_seconds_bucket{le=\"0.001\"} 1\n"
    assert_includes text, "tana_request_duration_seconds_bucket{le=\"0.0025\"} 1\n"
    assert_includes text, "tana_request_duration_seconds_bucket{le=\"0.005\"} 2\n"
    assert_includes text, "tana_request_duration_seconds_bucket{le=\"+Inf\"} 2\n"
    assert_includes text, "tana_request_duration_seconds_sum 0.003500\n"
    assert_includes text, "tana_request_duration_seconds_count 2\n"
    assert_includes text, "tana_request_queue_seconds_count 2\n"
    refute_includes text, "tana_cluster_workers_reporting"

    data = JSON.parse(Metrics.json({ "requests_total" => 2 }, {}, counters.histograms, workers: 3))
    duration = data.dig("histograms", "request_duration_seconds")
    assert_equal 13, duration["le"].length
    assert_equal [1, 0, 1], duration["counts"].first(3)
    assert_equal 2, duration["count"]
    assert_in_delta 0.0035, duration["sum"]
    assert_equal 3, data["workers_reporting"]
    assert_equal "0.000001", Metrics.seconds(1)
    assert_equal "12.003500", Metrics.seconds(12_003_500)
  end

  def test_snapshot_round_trip_and_counters_only
    histograms = Array.new(Counters::HISTOGRAM_SIZE, 0)
    histograms[0] = 4
    text = Metrics.snapshot({ "requests_total" => 7, "connections_active" => 2 }, { "timeout.idle" => 3 }, histograms)

    stats = {}
    events = {}
    merged = Array.new(Counters::HISTOGRAM_SIZE, 0)
    Metrics.merge_snapshot(text, stats, events, merged, false)
    Metrics.merge_snapshot(text, stats, events, merged, false)
    assert_equal({ "requests_total" => 14, "connections_active" => 4 }, stats)
    assert_equal({ "timeout.idle" => 6 }, events)
    assert_equal 8, merged[0]

    retired = {}
    Metrics.merge_snapshot(text, retired, {}, Array.new(Counters::HISTOGRAM_SIZE, 0), true)
    assert_equal({ "requests_total" => 7 }, retired, "gauges are left out")
  end

  def test_cluster_sums_live_gauges_and_preserves_worker_limits
    stats = { "max_threads" => 7, "max_connections" => 50, "connections_active" => 3, "body_buffered_bytes" => 512 }
    histograms = Counters.new.histograms
    snapshot = Metrics.snapshot(stats, {}, histograms)
    Metrics.merge_snapshot(snapshot, stats, {}, histograms, false)
    assert_equal 7, stats["max_threads"]
    assert_equal 50, stats["max_connections"]
    assert_equal 6, stats["connections_active"]
    assert_equal 1024, stats["body_buffered_bytes"]
    Metrics.merge_snapshot(snapshot, stats, {}, Array.new(Counters::HISTOGRAM_SIZE, 0), true)
    assert_equal 1024, stats["body_buffered_bytes"]
  end

  def test_request_limit_spreads_the_slots
    assert_equal [400, 410, 420, 430], Array.new(4) { |slot| Tana::Server::Cluster.request_limit(400, slot, 4) }
    assert_equal [3, 3], Array.new(2) { |slot| Tana::Server::Cluster.request_limit(3, slot, 2) }
    assert_equal 0, Tana::Server::Cluster.request_limit(0, 1, 2)
  end

  def test_latency_histograms_are_opt_in
    [Tana::Server, Tana::Server::Reactor].each do |type|
      [:default, :access_log, :metrics, :histograms, :metrics_with_log].each do |mode|
        check_timing(type, mode)
      end
    end
  end

  def check_timing(type, mode)
    config = Tana::Server::Config.new
    lines = []
    if [:access_log, :metrics_with_log].include?(mode)
      config.access_log = Object.new
      config.access_log.define_singleton_method(:log) { |line| lines << line }
    end
    config.metrics_path = "/metrics" if [:metrics, :metrics_with_log].include?(mode)
    config.latency_histograms = true if mode == :histograms
    server = type.new(->(_request, response) { response.deliver("ok") }, config)
    Tana::Server::HTTP1.enable(server) if type == Tana::Server
    server.listen_unix(@socket)
    server.start
    begin
      assert_equal "ok", fetch_h1("/")
      client = Tana::Client.unix(@socket)
      client.start
      assert_equal 200, client.request("GET", "/").status
    ensure
      client&.close
      server.stop
    end
    assert_equal 2, server.counters.requests_total
    assert_equal 0, server.counters.requests_active
    histograms = server.counters.histograms
    count = [:metrics, :histograms, :metrics_with_log].include?(mode) ? 2 : 0
    assert_equal count, histograms.slice(Counters::DURATION_AT, Counters::BUCKETS).sum
    assert_equal count, histograms.slice(Counters::QUEUE_AT, Counters::BUCKETS).sum
    if config.access_log
      assert_equal 2, lines.length
      lines.each { |line| assert_match(/queue=\S+ seconds=\S+/, line) }
    end
  end

  def test_metrics_record_queue_wait_without_access_logging
    config = Tana::Server::Config.new
    config.metrics_path = "/metrics"
    config.max_threads = 1
    server = Tana::Server.new(->(_request, response) { response.deliver("ok") }, config)
    Tana::Server::HTTP1.enable(server)
    server.listen_unix(@socket)
    server.start
    check_queued_request(server) { fetch_h1("/") }
    client = Tana::Client.unix(@socket)
    client.start
    check_queued_request(server) { client.request("GET", "/").body }
  ensure
    client&.close
    server&.stop
  end

  def check_queued_request(server, &fetch)
    before = server.counters.histograms[Counters::QUEUE_SUM]
    assert server.pool.try_acquire_inline
    begin
      request = Thread.new(&fetch)
      assert eventually(2) { server.pool.queued == 1 }
    ensure
      server.pool.release_inline
    end
    assert_equal "ok", request.value
    assert eventually { server.counters.histograms[Counters::QUEUE_SUM] > before }
  end

  def test_endpoint_histogram_counts_the_app_requests
    config = Tana::Server::Config.new
    config.metrics_path = "/metrics"
    server = Tana::Server.new(->(_request, response) { response.deliver("ok") }, config)
    port = server.listen_tcp("127.0.0.1", 0)
    server.start
    client = Tana::Client.tcp("127.0.0.1", port)
    client.start
    3.times { assert_equal 200, client.request("GET", "/a").status }
    data = JSON.parse(client.request("GET", "/metrics", [["accept", "application/json"]]).body)

    assert_equal 3, data["requests_total"]
    assert_equal 3, data.dig("histograms", "request_duration_seconds", "count")
    assert_equal 3, data.dig("histograms", "request_queue_seconds", "count")
    refute data.key?("workers_reporting")
  ensure
    client&.close
    server&.stop
  end

  def fetch_h1(path, accept: nil)
    socket = UNIXSocket.new(@socket)
    socket.timeout = 5.0
    socket.write("GET #{path} HTTP/1.1\r\nHost: example.test\r\nConnection: close\r\n#{accept ? "Accept: #{accept}\r\n" : ""}\r\n")
    socket.read.split("\r\n\r\n", 2)[1]
  ensure
    socket&.close
  end

  def start_cluster(cluster_class: Tana::Server::Cluster, **options)
    config = Tana::Server::Config.new
    config.goaway_delay = 0.0
    config.drain_timeout = 1.0
    config.metrics_path = "/metrics"
    app = ->(_request, response) { response.deliver(Process.pid.to_s) }
    @cluster = cluster_class.new(workers: 2, app: app, config: config, http1: true, notify_file: @state, **options)
    @cluster.listen_unix(@socket)
    @thread = Thread.new { @cluster.run(trap: false) }
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 10
    sleep 0.02 until (File.exist?(@state) && File.read(@state).include?("READY=1")) || Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
  end

  def stop_cluster
    @cluster&.stop
    assert @thread.join(10.0), "cluster did not stop" if @thread
  end

  # Waits until the block returns a truthy value, and returns it.
  def eventually(timeout = 5.0)
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + timeout
    loop do
      value = yield
      return value if value || Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline

      sleep 0.1
    end
  end

  def test_cluster_metrics_sum_the_workers
    start_cluster
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    pids = Array.new(20) { fetch_h1("/a").to_i }.uniq

    # Each scrape sees its own live counters and its peers' last snapshots.
    json = Thread.new do
      eventually do
        data = JSON.parse(fetch_h1("/metrics", accept: "application/json"))
        data if data["requests_total"] == 20 && data["workers_reporting"] == 2
      end
    end
    prometheus = Thread.new do
      eventually do
        text = fetch_h1("/metrics")
        text if text.include?("tana_cluster_workers_reporting 2\n") && text.include?("tana_request_duration_seconds_count 20\n")
      end
    end
    aggregate = eventually do
      value = @cluster.stats["aggregate"]
      value if value && value["requests_total"] == 20 && value["workers_reporting"] == 2
    end
    data = json.value
    text = prometheus.value
    refute_nil data, "JSON totals did not converge"
    refute_nil text, "Prometheus totals did not converge"
    refute_nil aggregate, "supervisor totals did not converge"
    assert_equal 20, data.dig("histograms", "request_duration_seconds", "count")
    assert_includes [0, 1], data["worker"]
    assert_includes text, "tana_requests_total 20\n"
    assert_equal 20, aggregate["histograms"][Counters::DURATION_AT, Counters::BUCKETS].sum
    elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
    assert_operator aggregate["histograms"][Counters::DURATION_SUM], :<=, elapsed * 20_000_000
    assert_operator pids.length, :>=, 1
  ensure
    stop_cluster
  end

  # A worker at its request limit keeps serving until its replacement
  # is ready: the cluster never runs with fewer workers.
  def test_recycled_worker_is_replaced_before_it_exits
    start_cluster(max_requests: 3)
    initial = @cluster.worker_pids.sort
    low = 2
    stop = false
    watcher = Thread.new do
      until stop
        low = [low, @cluster.worker_pids.length].min
        sleep 0.002
      end
    end
    replaced = eventually(8.0) do
      fetch_h1("/a")
      (@cluster.worker_pids & initial).empty?
    end
    stop = true
    watcher.join

    assert replaced, "the workers were not replaced"
    assert_equal 2, low, "the cluster ran with fewer workers"
    assert_operator @cluster.restarts, :>=, 2
  ensure
    stop = true
    stop_cluster
  end

  class InterruptedDrain < Tana::Server::Cluster
    def request_replacement(slot)
      super
      exit!(0)
    end
  end

  def test_recycling_publishes_counts_before_drain
    start_cluster(cluster_class: InterruptedDrain, max_requests: 1)
    pid = fetch_h1("/a").to_i
    assert_operator pid, :>, 0
    assert eventually { !@cluster.worker_pids.include?(pid) }
    assert eventually { @cluster.stats.dig("aggregate", "requests_total") == 1 }
  ensure
    stop_cluster
  end

  # Workers recycle after 3 requests: the totals keep the requests of
  # the workers that exited.
  def test_cluster_totals_survive_worker_recycling
    start_cluster(max_requests: 3)
    pids = []
    24.times do
      body = nil
      eventually { body = fetch_h1("/a") rescue nil }
      pids << body.to_i
      sleep 0.05
    end

    aggregate = eventually(8.0) do
      value = @cluster.stats["aggregate"]
      value if value && value["requests_total"] == 24
    end
    refute_nil aggregate, "the totals lost requests: #{@cluster.stats["aggregate"].inspect}"
    assert_operator pids.uniq.length, :>, 2, "the workers recycled"
    assert_operator @cluster.restarts, :>=, 1
    assert_equal 24, aggregate["histograms"][Counters::DURATION_AT, Counters::BUCKETS].sum
  ensure
    stop_cluster
  end
end
