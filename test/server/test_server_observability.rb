require "test_helper"
require "json"
require "socket"
require "stringio"
require "tana/client"
require "tana/server"
require "tana/server/http1"
require "tana/server/lifecycle"
require "tana/server/reactor"
require "tana/cli/command"

class TestServerObservability < Minitest::Test
  def app
    lambda do |request, response|
      response.deliver("app:#{request.path}")
    end
  end

  def http1_get(port, path, accept: nil)
    sock = TCPSocket.new("127.0.0.1", port)
    req = +"GET #{path} HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n"
    req << "Accept: #{accept}\r\n" if accept
    req << "\r\n"
    sock.write(req)
    raw = sock.read
    sock.close
    raw
  end

  def test_threaded_server_metrics_prometheus_and_json_over_h2_and_h1
    config = Tana::Server::Config.new
    config.metrics_path = "/metrics"
    server = Tana::Server.new(app, config)
    Tana::Server::HTTP1.enable(server)
    port = server.listen_tcp("127.0.0.1", 0)
    server.start

    begin
      client = Tana::Client.tcp("127.0.0.1", port)
      client.start

      # Hit app once so requests_total >= 1
      app_resp = client.request("GET", "/hello")
      assert_equal 200, app_resp.status
      assert_equal "app:/hello", app_resp.body

      # Default Prometheus text over HTTP/2
      prom = client.request("GET", "/metrics")
      assert_equal 200, prom.status
      assert_includes prom.fields["content-type"], "text/plain"
      assert_includes prom.body, "tana_requests_total 1\n"
      assert_includes prom.body, "tana_connections_total "
      assert_includes prom.body, "tana_pool_busy "

      # JSON when Accept: application/json over HTTP/2
      json_resp = client.request("GET", "/metrics", [["accept", "application/json"]])
      assert_equal 200, json_resp.status
      assert_equal "application/json", json_resp.fields["content-type"]
      data = JSON.parse(json_resp.body)
      assert_equal 1, data["requests_total"]
      assert_operator data["connections_total"], :>=, 1
      assert_kind_of Hash, data["events"]
      client.close

      # HTTP/1.1 Prometheus & JSON
      h1_prom = http1_get(port, "/metrics")
      assert_includes h1_prom, "HTTP/1.1 200 OK\r\n"
      assert_includes h1_prom, "tana_requests_total 1\n"

      h1_json = http1_get(port, "/metrics", accept: "application/json")
      assert_includes h1_json, "content-type: application/json\r\n"
      body = h1_json.split("\r\n\r\n", 2)[1]
      parsed = JSON.parse(body)
      assert_equal 1, parsed["requests_total"]
    ensure
      server.stop
    end
  end

  def test_reactor_metrics_prometheus_and_json_over_h2_and_h1
    config = Tana::Server::Config.new
    config.metrics_path = "/metrics"
    reactor = Tana::Server::Reactor.new(app, config)
    port = reactor.listen_tcp("127.0.0.1", 0)
    reactor.start

    begin
      client = Tana::Client.tcp("127.0.0.1", port)
      client.start
      assert_equal "app:/hi", client.request("GET", "/hi").body

      prom = client.request("GET", "/metrics")
      assert_equal 200, prom.status
      assert_includes prom.body, "tana_requests_total 1\n"
      assert_includes prom.body, "tana_fibers_active "

      json_resp = client.request("GET", "/metrics", [["accept", "application/json"]])
      assert_equal 200, json_resp.status
      data = JSON.parse(json_resp.body)
      assert_equal 1, data["requests_total"]
      assert data.key?("fibers_active")
      client.close

      h1_prom = http1_get(port, "/metrics")
      assert_includes h1_prom, "HTTP/1.1 200 OK\r\n"
      assert_includes h1_prom, "tana_requests_total 1\n"
    ensure
      reactor.stop
    end
  end

  def test_lifecycle_dump_threads_writes_backtraces_without_stopping
    config = Tana::Server::Config.new
    config.goaway_delay = 0.0
    config.drain_timeout = 1.0
    server = Tana::Server.new(app, config)
    port = server.listen_tcp("127.0.0.1", 0)

    dump_io = StringIO.new
    lifecycle = Tana::Server::Lifecycle.new(server, dump_io: dump_io)
    runner = Thread.new { lifecycle.run(trap: false) }

    begin
      # Wait until server accepts a request
      client = nil
      50.times do
        begin
          client = Tana::Client.tcp("127.0.0.1", port)
          client.start
          break
        rescue SystemCallError, EOFError
          sleep(0.02)
        end
      end
      refute_nil client
      assert_equal "app:/before", client.request("GET", "/before").body

      # Trigger thread dump and wait briefly for lifecycle loop to write it
      lifecycle.dump_threads
      50.times do
        break if dump_io.string.include?("tana: thread dump")
        sleep(0.02)
      end

      output = dump_io.string
      assert_includes output, "tana: thread dump"
      assert_includes output, "Thread"

      # Server must still be running and serving requests!
      assert_equal "app:/after", client.request("GET", "/after").body
      client.close
    ensure
      lifecycle.stop
      runner.join(3.0)
    end
  end

  def test_cli_parses_metrics_path
    opts = Tana::CLI::Command.parse(["--metrics-path", "/internal/metrics"])
    config = Tana::CLI::Command.configure_app(Tana::Server::Config.new, opts, nil)
    assert_equal "/internal/metrics", config.metrics_path
  end

  def test_cli_warns_when_metrics_path_has_no_trusted_proxy
    out = StringIO.new
    old_stderr = $stderr
    begin
      $stderr = out
      config = Tana::Server::Config.new
      config.metrics_path = "/metrics"
      Tana::Server::Metrics.warn_proxy(config)
      assert_includes out.string, "without a trusted proxy"

      out.truncate(0)
      out.rewind
      config.proxy = Tana::Server::Proxy.new(Tana::Server::Proxy::FORWARDED, ["127.0.0.1"])
      Tana::Server::Metrics.warn_proxy(config)
      assert_empty out.string
    ensure
      $stderr = old_stderr
    end
  end

  def test_metrics_json_preserves_utf8
    hist = Array.new(Tana::Server::Counters::HISTOGRAM_SIZE, 0)
    body = Tana::Server::Metrics.json({}, { "café" => 3 }, hist)
    assert_equal 3, JSON.parse(body).fetch("events").fetch("café")
  end

  def test_metrics_json_escapes_control_and_binary_bytes
    config = Tana::Server::Config.new
    events = { "custom\r\t\x01event\x80".b => 3 }
    hist = Array.new(Tana::Server::Counters::HISTOGRAM_SIZE, 0)
    body = Tana::Server::Metrics.body({ "connections_active" => 1 }, events, hist, config, true)
    parsed = JSON.parse(body)
    assert_equal 1, parsed.fetch("connections_active")
    assert_equal 3, parsed.fetch("events").values.first
  end

  def test_metrics_snapshot_preserves_event_names_with_spaces
    hist = Array.new(Tana::Server::Counters::HISTOGRAM_SIZE, 0)
    snap = Tana::Server::Metrics.snapshot({}, { "custom event" => 7 }, hist)
    events_out = {}
    Tana::Server::Metrics.merge_snapshot(snap, {}, events_out, Array.new(Tana::Server::Counters::HISTOGRAM_SIZE, 0), false)
    assert_equal 7, events_out["custom event"], "Metrics.merge_snapshot silently dropped event name containing a space"
  end

  def test_half_open_metrics_and_health_streams_release_stream_slot_and_header_budget
    [Tana::Server, Tana::Server::Reactor].each do |mode|
      config = Tana::Server::Config.new
      config.metrics_path = "/metrics"
      config.health_path = "/up"
      config.body_buffer_limit = 10
      config.stream_request_bodies = true
      config.max_concurrent_streams = 2
      config.error_handler = ->(_, _) {}
      srv = mode.new(app, config)
      port = srv.listen_tcp("127.0.0.1", 0)
      srv.start

      client = Tana::Client.tcp("127.0.0.1", port, timeout: 2.0)
      client.start
      pad = ["x-pad", "a" * 2000]
      client.send_headers(1, [[":method", "GET"], [":scheme", "http"], [":authority", "localhost"], [":path", "/metrics"], pad], false)
      client.send_data(1, "x" * 20, false)
      client.send_headers(3, [[":method", "HEAD"], [":scheme", "http"], [":authority", "localhost"], [":path", "/metrics"], pad], false)
      client.send_data(3, "x" * 20, false)
      client.send_headers(5, [[":method", "GET"], [":scheme", "http"], [":authority", "localhost"], [":path", "/up"]], false)
      client.send_data(5, "x" * 20, false)

      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 0.5
      sleep(0.01) while srv.header_budget.used > 0 && Process.clock_gettime(Process::CLOCK_MONOTONIC) < deadline

      assert_equal 0, srv.header_budget.used, "#{mode} leaked header_budget on half-open /metrics streams"
      resp = client.request("GET", "/after")
      assert_equal 200, resp.status, "#{mode} leaked half-open builtin streams against max_concurrent_streams (reset=#{resp.reset_code})"
    ensure
      client&.close
      srv&.stop(1.0)
    end
  end
end
