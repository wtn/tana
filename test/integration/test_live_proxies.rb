require "test_helper"
require "support/nginx_helper"
require "fileutils"
require "net/http"
require "tmpdir"
require "tana/server"
require "tana/server/http1"
require "tana/server/control"
require "tana/sse"
require "json"

class TestLiveProxies < Minitest::Test
  include NginxTest

  HAPROXY = ENV.fetch("HAPROXY", "haproxy")
  ROOT = File.expand_path("../..", __dir__)

  def setup
    @dir = Dir.mktmpdir("tana-live", "/tmp")
    @log = File.join(@dir, "proxy.log")
    @socket = File.join(@dir, "control")
  end

  def teardown
    @stop = true
    [@nginx, @haproxy, @supervisor].compact.each do |pid|
      Process.kill("TERM", pid)
      Process.wait(pid)
    rescue Errno::ESRCH, Errno::ECHILD
      nil
    end
    @server&.stop
    FileUtils.remove_entry(@dir)
  end

  def wait_until
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 12
    loop do
      value = yield
      return value if value

      flunk File.read(@log) if Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline
      sleep 0.03
    end
  end

  def serve(&app)
    config = Tana::Server::Config.new
    config.health_path = "/up"
    @server = Tana::Server.new(app, config)
    Tana::Server::HTTP1.enable(@server)
    port = @server.listen_tcp("127.0.0.1", 0)
    @server.start
    port
  end

  def get(port, path = "/")
    http = Net::HTTP.new("127.0.0.1", port, nil)
    http.max_retries = 0
    http.read_timeout = 4
    response = http.get(path)
    raise "HTTP #{response.code} #{response.body} #{File.read(@log)}" unless response.code == "200"

    response.body
  end

  def status
    JSON.parse(Tana::Server::Control.send_command(@socket, "status"))
  rescue SystemCallError, IOError
    {}
  end

  def worker_pids
    JSON.parse(Tana::Server::Control.send_command(@socket, "stats")).fetch("stats").fetch("worker_pids")
  end

  def start_cluster(primary, ipv6)
    file = File.join(@dir, "app.rb")
    File.write(file, <<~APP)
      Tana.config.goaway_delay = 0.5
      Tana.app = lambda do |request, response|
        if request.path == "/stream"
          response.write("before")
          200.times do
            break if File.exist?(#{File.join(@dir, "finish").inspect})

            sleep 0.01
          end
          response.write("after")
        else
          response.deliver(request.remote_address)
        end
      end
    APP
    @supervisor = Process.spawn(
      RbConfig.ruby, "-I", File.join(ROOT, "lib"), File.join(ROOT, "exe/tana"), "serve", file,
      "--workers", "2", "--listen", "127.0.0.1:#{primary}", "--listen", "[::1]:#{ipv6}",
      "--control-unix", @socket, "--health-path", "/up", "--h1", "--h2c", "--proxy-header", "x-forwarded-for",
      "--trust-proxy", "127.0.0.1", out: [@log, "a"], err: [:child, :out],
    )
    wait_until { status["workers_live"] == 2 }
  end

  def start_haproxy(primary, spare)
    port = free_port
    config = File.join(@dir, "haproxy.cfg")
    File.write(config, <<~CONF)
      global
        nbthread 1
        log stdout format raw local0
      defaults
        mode http
        timeout connect 1s
        timeout client 5s
        timeout server 5s
      frontend web
        bind 127.0.0.1:#{port}
        bind [::1]:#{port}
        default_backend cluster
      backend cluster
        log global
        option log-health-checks
        option forwardfor
        option httpchk
        http-check send meth GET uri /up ver HTTP/1.1 hdr host localhost
        http-check expect status 200
        server primary 127.0.0.1:#{primary} proto h2 check check-proto h2 inter 50ms fall 1 rise 1
        server spare 127.0.0.1:#{spare} backup check inter 50ms fall 1 rise 1
    CONF
    @haproxy = Process.spawn(HAPROXY, "-db", "-f", config, out: [@log, "a"], err: [:child, :out])
    wait_for_port(port)
    wait_until { get(port) == "127.0.0.1" }
    port
  end

  def drain_during_stream(port)
    log_offset = File.size(@log)
    body = +""
    Net::HTTP.new("127.0.0.1", port, nil).request(Net::HTTP::Get.new("/stream")) do |response|
      response.read_body do |chunk|
        if body.empty?
          assert_equal "before", chunk
          Process.kill("TERM", @supervisor)
          wait_until { get(port) == "backup" }
          File.write(File.join(@dir, "finish"), "")
        end
        body << chunk
      end
    end
    assert_equal "beforeafter", body
    assert_match(/primary.*(?:code: 503|status 503)/i, File.read(@log, nil, log_offset))
  end

  def test_haproxy_keeps_serving_during_restart_reexec_and_drain
    skip "HAProxy unavailable" unless system(HAPROXY, "-v", out: File::NULL, err: File::NULL)

    spare = serve { |_, response| response.deliver("backup") }
    primary = free_port
    ipv6 = TCPServer.open("::1", 0) { |listener| listener.local_address.ip_port }
    start_cluster(primary, ipv6)
    port = start_haproxy(primary, spare)
    worker = Thread.new do
      results = []
      until @stop
        results << get(port)
        sleep 0.01
      end
      results
    end
    old = worker_pids
    Process.kill("USR1", @supervisor)
    wait_until { (old & worker_pids).empty? }
    Process.kill("USR2", @supervisor)
    next_pid = wait_until do
      pid = status["pid"]
      pid if pid && pid != @supervisor
    end
    Process.wait(@supervisor)
    @supervisor = next_pid
    assert_equal "::1", Net::HTTP.new("::1", ipv6, nil).get("/").body
    # HAProxy may still be routing to the spare until its next health check.
    wait_until do
      response = Net::HTTP.new("::1", port, nil).get("/")
      assert_equal "200", response.code
      assert_includes ["::1", "backup"], response.body
      response.body == "::1"
    end
    drain_during_stream(port)
    @stop = true
    results = worker.value
    assert_includes results, "127.0.0.1"
    assert_empty results.uniq - ["127.0.0.1", "backup"], File.read(@log)
  ensure
    @stop = true
    worker&.join if worker&.alive?
  end

  def test_sse_survives_nginx_reload_and_resumes
    port = serve do |request, response|
      events = Tana::SSE.new(response)
      start = request["last-event-id"] ? request["last-event-id"].to_i + 1 : 0
      (start...10).each do |i|
        events.event("event #{i}", id: i.to_s)
        sleep 0.03
      end
      events.close
    end
    proxy = free_port
    start_nginx(proxy, <<~CONF)
      location / {
        proxy_pass http://127.0.0.1:#{port};
        proxy_http_version 1.1;
        proxy_buffering off;
      }
    CONF
    body = +""
    Net::HTTP.new("127.0.0.1", proxy, nil).request(Net::HTTP::Get.new("/")) do |response|
      response.read_body do |chunk|
        Process.kill("HUP", @nginx) if body.empty?
        body << chunk
      end
    end
    assert_equal (0...10).to_a, body.scan(/^id: *(\d+)/).flatten.map(&:to_i)
    resumed = Net::HTTP.new("127.0.0.1", proxy, nil).get("/", "Last-Event-ID" => "7")
    assert_equal [8, 9], resumed.body.scan(/^id: *(\d+)/).flatten.map(&:to_i)
    wait_until { @server.stats["connections_active"].zero? }
  end
end
