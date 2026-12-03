require "test_helper"
require "json"
require "net/http"
require "socket"
require "tmpdir"
require "tana/client"

# A generated Rails app (rails new --api) with Active Record on SQLite,
# through `tana serve config.ru` behind HAProxy. The app runs in its
# own bundle. Skipped when rails, an offline bundle of the app or
# haproxy is unavailable.
#
# The pool of Tana runs app code on more distinct threads over time
# than its slot count, and Active Record leases a connection to the
# thread that runs a request. The Active Record pool has as many
# connections as Tana has slots.
class TestRailsActiveRecord < Minitest::Test
  include TanaTest

  ROOT = File.expand_path("../..", __dir__)
  HAPROXY = ENV.fetch("HAPROXY", "haproxy")
  SLOTS = 5
  CLIENTS = 16
  REQUESTS_EACH = 25
  # The environment without the bundle of Tana.
  UNBUNDLED = ENV.keys.grep(/\ABUNDLE|\ARUBYOPT\z|\ARUBYLIB\z/).to_h { |name| [name, nil] }.freeze

  INITIALIZER = <<~RUBY.freeze
    # The threads that ran app code.
    module TanaThreads
      SEEN = {}
      LOCK = Mutex.new

      def self.note
        LOCK.synchronize { SEEN[Thread.current.object_id] = Thread.current.name.to_s }
      end

      def self.count
        LOCK.synchronize { SEEN.size }
      end
    end

    Rails.application.config.after_initialize do
      ActiveRecord::Base.connection_pool.with_connection do |connection|
        unless connection.table_exists?(:counters)
          connection.create_table(:counters) { |table| table.integer :value, null: false, default: 0 }
        end
      end
      Counter.find_or_create_by!(id: 1)
    end
  RUBY

  CONTROLLER = <<~RUBY.freeze
    class CountersController < ApplicationController
      # Writes and reads one row.
      def bump
        TanaThreads.note
        Counter.where(id: 1).update_all("value = value + 1")
        render json: { value: Counter.find(1).value }
      end

      def stats
        render json: { pool: ActiveRecord::Base.connection_pool.stat, threads: TanaThreads.count, value: Counter.find(1).value }
      end
    end
  RUBY

  def run_unbundled(*command, chdir:, env: {})
    output = IO.popen(UNBUNDLED.merge(env), command, chdir: chdir, err: [:child, :out], &:read)
    [$?.success?, output]
  rescue SystemCallError => e
    [false, e.message]
  end

  def free_port
    server = TCPServer.new("127.0.0.1", 0)
    port = server.local_address.ip_port
    server.close
    port
  end

  def generate_app
    ok, output = run_unbundled(
      "rails", "new", "arapp", "--api", "--minimal", "--skip-git", "--skip-bundle", "--skip-test", "--skip-docker", "--skip-ci",
      "--skip-kamal", "--skip-thruster", "--skip-solid", "--skip-rubocop", "--skip-brakeman", "--skip-bundler-audit", "--database=sqlite3",
      chdir: @dir,
    )
    skip "rails new did not run: #{output.lines.last}" unless ok

    @app = File.join(@dir, "arapp")
    ok, output = run_unbundled("bundle", "install", "--local", chdir: @app)
    skip "the gems of the generated app are not installed: #{output.lines.last}" unless ok

    File.write(File.join(@app, "app/models/counter.rb"), "class Counter < ApplicationRecord\nend\n")
    File.write(File.join(@app, "app/controllers/counters_controller.rb"), CONTROLLER)
    File.write(File.join(@app, "config/initializers/tana.rb"), INITIALIZER)
    File.write(File.join(@app, "config/routes.rb"), "Rails.application.routes.draw do\n  post \"/bump\", to: \"counters#bump\"\n  get \"/stats\", to: \"counters#stats\"\nend\n")
  end

  def start_tana
    @socket = File.join(@dir, "tana.sock")
    @log = File.join(@dir, "tana.log")
    command = ["bundle", "exec", "ruby", "-I", File.join(ROOT, "lib"), File.join(ROOT, "exe/tana"), "serve", "config.ru",
               "--unix", @socket, "--threads", SLOTS.to_s, "--health-path", "/up"]
    env = UNBUNDLED.merge("RAILS_ENV" => "development", "RAILS_MAX_THREADS" => SLOTS.to_s)
    @tana = Process.spawn(env, *command, chdir: @app, out: [@log, "a"], err: [:child, :out])
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 40
    sleep 0.05 until File.socket?(@socket) || Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
    flunk "the Rails app did not start:\n#{File.read(@log)}" unless File.socket?(@socket)
  end

  def start_haproxy
    @port = free_port
    File.write(File.join(@dir, "haproxy.cfg"), <<~CFG)
      global
        nbthread 1
      defaults
        mode http
        timeout connect 2s
        timeout client 30s
        timeout server 30s
      frontend web
        bind 127.0.0.1:#{@port}
        default_backend tana
      backend tana
        option httpchk
        http-check send meth GET uri /up
        http-check expect status 200
        server app unix@#{@socket} proto h2 check check-proto h2 inter 100ms fall 2 rise 1
    CFG
    @haproxy = Process.spawn(HAPROXY, "-db", "-f", File.join(@dir, "haproxy.cfg"), out: File::NULL, err: File::NULL)
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 5
    begin
      TCPSocket.new("127.0.0.1", @port).close
    rescue SystemCallError
      raise "haproxy did not start" if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline

      sleep 0.02
      retry
    end
    sleep 0.3
  end

  def setup
    skip "haproxy is not installed" unless system(HAPROXY, "-v", out: File::NULL, err: File::NULL)

    # HAProxy takes a socket path of at most 93 bytes.
    @dir = Dir.mktmpdir("tana-ar", "/tmp")
    generate_app
    start_tana
    start_haproxy
  end

  def teardown
    [@haproxy, @tana].compact.each do |pid|
      Process.kill("TERM", pid)
      Process.wait(pid)
    rescue SystemCallError
      nil
    end
    FileUtils.remove_entry(@dir) if @dir
  end

  def test_requests_above_the_slot_count_that_read_and_write_a_row
    statuses = Queue.new
    workers = Array.new(CLIENTS) do
      Thread.new do
        Net::HTTP.start("127.0.0.1", @port, read_timeout: 30) do |http|
          REQUESTS_EACH.times { statuses << http.post("/bump", "").code }
        end
      end
    end
    workers.each(&:join)
    codes = Array.new(statuses.size) { statuses.pop }
    stats = JSON.parse(Net::HTTP.get(URI("http://127.0.0.1:#{@port}/stats")))
    log = File.read(@log) + File.read(File.join(@app, "log/development.log"))
    puts "\n  Active Record pool: #{stats["pool"].inspect}; distinct app threads: #{stats["threads"]}; Tana slots: #{SLOTS}" if ENV["TANA_TEST_VERBOSE"]

    assert_equal ["200"], codes.uniq, log.lines.grep(/Error/).first(5).join
    assert_equal CLIENTS * REQUESTS_EACH, codes.length
    assert_equal CLIENTS * REQUESTS_EACH, stats["value"]
    refute_includes log, "ConnectionTimeoutError"
    assert_equal SLOTS, stats.dig("pool", "size")
    assert_equal 0, stats.dig("pool", "waiting")
    assert_operator stats.dig("pool", "connections"), :<=, SLOTS
    # Each connection is back in the pool, apart from the one of the
    # stats request itself.
    assert_operator stats.dig("pool", "busy"), :<=, 1
    assert_operator stats["threads"], :>=, 1
  end

  # 16 HTTP/2 connections straight to Tana: each connection has a
  # thread that reads it and runs the app when a slot is free, so
  # more distinct threads than slots run app code over time.
  def test_many_connections_with_more_app_threads_than_slots
    statuses = Queue.new
    workers = Array.new(CLIENTS) do
      Thread.new do
        one = Tana::Client.unix(@socket, timeout: 30.0)
        one.start
        REQUESTS_EACH.times { statuses << one.request("POST", "/bump", [[":authority", "127.0.0.1"], ["content-length", "0"]]).status }
        one.close
      end
    end
    workers.each(&:join)
    codes = Array.new(statuses.size) { statuses.pop }
    stats = JSON.parse(Net::HTTP.get(URI("http://127.0.0.1:#{@port}/stats")))
    log = File.read(@log) + File.read(File.join(@app, "log/development.log"))
    puts "\n  direct: Active Record pool: #{stats["pool"].inspect}; distinct app threads: #{stats["threads"]}; Tana slots: #{SLOTS}" if ENV["TANA_TEST_VERBOSE"]

    assert_equal [200], codes.uniq, log.lines.grep(/Error/).first(5).join
    assert_equal CLIENTS * REQUESTS_EACH, stats["value"]
    refute_includes log, "ConnectionTimeoutError"
    assert_equal 0, stats.dig("pool", "waiting")
    assert_operator stats.dig("pool", "connections"), :<=, SLOTS
    assert_operator stats.dig("pool", "busy"), :<=, 1
  end
  # One request at a time over 16 connections in turn. A slot is free
  # for each request, so the thread that reads the connection runs the
  # app, and more distinct threads than slots run app code.
  def test_light_load_runs_the_app_on_more_threads_than_slots
    connections = Array.new(CLIENTS) do
      one = Tana::Client.unix(@socket, timeout: 30.0)
      one.start
      one
    end
    codes = Array.new(CLIENTS * 10) do |i|
      connections[i % CLIENTS].request("POST", "/bump", [[":authority", "127.0.0.1"], ["content-length", "0"]]).status
    end
    stats = JSON.parse(connections[0].request("GET", "/stats", [[":authority", "127.0.0.1"]]).body)
    connections.each(&:close)
    log = File.read(@log) + File.read(File.join(@app, "log/development.log"))
    puts "\n  light load: Active Record pool: #{stats["pool"].inspect}; distinct app threads: #{stats["threads"]}; Tana slots: #{SLOTS}" if ENV["TANA_TEST_VERBOSE"]

    assert_equal [200], codes.uniq, log.lines.grep(/Error/).first(5).join
    assert_equal CLIENTS * 10, stats["value"]
    refute_includes log, "ConnectionTimeoutError"
    assert_operator stats["threads"], :>, SLOTS
    assert_equal 0, stats.dig("pool", "waiting")
    assert_operator stats.dig("pool", "connections"), :<=, SLOTS
    assert_operator stats.dig("pool", "busy"), :<=, 1
  end

end
