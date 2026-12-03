# Measures requests per second, latency, errors, CPU, allocations, RSS, and
# physical footprint of a server under load.
#
#   ruby -Ilib bench/throughput.rb KIND [seconds] [options]
#
# Kinds:
#   tana | tana-rack | tana-http1 | tana-http1-rack
#   tana-reactor | tana-reactor-rack | tana-reactor-h1 | tana-reactor-h1-rack
#   rails-threaded | rails-reactor | puma | falcon | BINARY
#   (append -tls to any tana/rails kind, or pass --tls, for TLS 1.3 over TCP)
#
# Options (also configurable via TANA_BENCH_* env vars):
#   --h2-mode multi|single|both  HTTP/2 multi-connection vs single-connection multiplexing (default: multi)
#   --tcp                        Use loopback TCP for cleartext Tana and Rails runs
#   --tls                        Enable TLS 1.3 over loopback TCP and run a separate handshake benchmark
#   --handshakes N               Fresh TCP connections and GETs before steady-state runs (default: 200)
#   --runs N                     Repeat each cell N times and report median + CV% (default: 1)
#   --warmup S                   Unmeasured load before the runs of each cell (default: 1)
#   --baseline PATH              Compare with a --json file of an earlier run; exit 1 on a regression
#   --tolerance PCT              Allowed loss of req/s and gain of CPU per request against the baseline (default: 15)
#   --workers N                  Worker count for Tana/Rails clustered runs (default: 1)
#   --threads N                  Max app threads for threaded servers (default: 16)
#   --db-pool N                  Active Record pool size for rails-* kinds (default: threads or 16)
#   --paths LIST                 Comma-separated request paths (default: /small,/2k,/100k,/sleep)
#   --concurrency LIST           Comma-separated concurrency levels (default: 1,16,64)
#   --json PATH                  Write structured baseline results to JSON
#
# Paths: /small (2 bytes), /2k, /100k, /sleep (5 ms sleep, then 2 bytes),
# /gc (server allocated objects and CPU time in microseconds). For rails-*
# kinds, /small reads one Active Record row, /2k queries 25 rows as JSON,
# /write inserts/updates a row, and /sleep reads + sleeps 5 ms.

require "fileutils"
require "json"
require "openssl"
require "socket"
require "tmpdir"
require "tana/cli/tune"
require "tana/client"
require "tana/http2/frame"

BODY_2K = ("x" * 2048).freeze
BODY_100K = ("x" * 102_400).freeze

def now
  Process.clock_gettime(Process::CLOCK_MONOTONIC)
end

RACK_APP = lambda do |env|
  body =
    case env["PATH_INFO"]
    when "/2k" then BODY_2K
    when "/100k" then BODY_100K
    when "/sleep"
      sleep(0.005)
      "ok"
    when "/gc" then "#{GC.stat(:total_allocated_objects)} #{Process.clock_gettime(Process::CLOCK_PROCESS_CPUTIME_ID, :microsecond)}"
    else "ok"
    end
  [200, { "content-type" => "text/plain", "content-length" => body.bytesize.to_s }, [body]]
end

def build_rails_ar_app(db_path, pool_size)
  require "active_record"
  require "sqlite3"

  ActiveRecord::Base.establish_connection(
    adapter: "sqlite3",
    database: db_path,
    pool: pool_size,
    timeout: 5000,
  )
  ActiveRecord::Base.connection.execute("PRAGMA journal_mode=WAL")
  ActiveRecord::Base.connection.execute("PRAGMA synchronous=NORMAL")
  ActiveRecord::Schema.define do
    unless table_exists?(:bench_items)
      create_table :bench_items do |t|
        t.string :name, null: false
        t.integer :score, null: false, default: 0
      end
    end
  end

  model = Class.new(ActiveRecord::Base) do
    self.table_name = "bench_items"
  end

  if model.count == 0
    100.times { |i| model.create!(name: "item-#{i}", score: i * 10) }
  end

  ids = model.pluck(:id)
  ActiveRecord::Base.connection_pool.release_connection
  lambda do |env|
    body =
      case env["PATH_INFO"]
      when "/gc"
        "#{GC.stat(:total_allocated_objects)} #{Process.clock_gettime(Process::CLOCK_PROCESS_CPUTIME_ID, :microsecond)}"
      when "/2k"
        rows = ActiveRecord::Base.connection_pool.with_connection do
          model.limit(25).pluck(:id, :name, :score)
        end
        JSON.generate(rows)
      when "/write"
        ActiveRecord::Base.connection_pool.with_connection do
          item = model.find(ids[rand(ids.length)])
          item.update!(score: item.score + 1)
          "ok:#{item.score}"
        end
      when "/sleep"
        name = ActiveRecord::Base.connection_pool.with_connection { model.find(ids[0]).name }
        sleep(0.005)
        name
      else
        ActiveRecord::Base.connection_pool.with_connection { model.find(ids[rand(ids.length)]).name }
      end
    [200, { "content-type" => "text/plain", "content-length" => body.bytesize.to_s }, [body]]
  end
end

def generate_self_signed_tls
  ca_key = OpenSSL::PKey::EC.generate("prime256v1")
  ca = make_cert("/CN=Tana Bench CA", ca_key, nil, nil, true)
  key = OpenSSL::PKey::EC.generate("prime256v1")
  leaf = make_cert("/CN=localhost", key, ca, ca_key, false)
  { ca: ca, chain: leaf.to_pem + ca.to_pem, key: key.to_pem }
end

def make_cert(subject, key, issuer, issuer_key, is_ca)
  cert = OpenSSL::X509::Certificate.new
  cert.version = 2
  cert.serial = is_ca ? 1 : 2
  cert.subject = OpenSSL::X509::Name.parse(subject)
  cert.issuer = issuer ? issuer.subject : cert.subject
  cert.public_key = key
  cert.not_before = Time.now - 60
  cert.not_after = Time.now + 3600
  ef = OpenSSL::X509::ExtensionFactory.new
  ef.subject_certificate = cert
  ef.issuer_certificate = issuer || cert
  cert.add_extension(ef.create_extension("basicConstraints", is_ca ? "CA:TRUE" : "CA:FALSE", true))
  cert.add_extension(ef.create_extension("subjectAltName", "DNS:localhost,IP:127.0.0.1")) unless is_ca
  cert.sign(issuer_key || key, "SHA256")
  cert
end

def open_endpoint(endpoint, alpn: nil)
  if endpoint[:tls]
    raw = TCPSocket.new(endpoint[:host], endpoint[:port])
    raw.setsockopt(Socket::IPPROTO_TCP, Socket::TCP_NODELAY, 1)
    ctx = OpenSSL::SSL::SSLContext.new
    ctx.min_version = OpenSSL::SSL::TLS1_3_VERSION
    ctx.verify_mode = OpenSSL::SSL::VERIFY_NONE
    ctx.alpn_protocols = [alpn] if alpn
    ssl = OpenSSL::SSL::SSLSocket.new(raw, ctx)
    ssl.hostname = "localhost"
    ssl.sync_close = true
    ssl.connect
    ssl
  elsif endpoint[:unix]
    UNIXSocket.new(endpoint[:unix])
  else
    raw = TCPSocket.new(endpoint[:host], endpoint[:port])
    raw.setsockopt(Socket::IPPROTO_TCP, Socket::TCP_NODELAY, 1)
    raw
  end
end

# Keep-alive HTTP/1.1 client supporting UNIX, cleartext TCP, and TLS TCP.
class Http1Client
  def initialize(endpoint)
    @endpoint = endpoint
    connect
  end

  def get(path)
    attempts = 0
    begin
      attempts += 1
      request(path)
    rescue EOFError, Errno::EPIPE, Errno::ECONNRESET, Errno::ENOTCONN
      raise if attempts > 2

      close
      connect
      retry
    end
  end

  def close
    @socket.close unless @socket.nil? || @socket.closed?
  rescue IOError, SystemCallError
    nil
  end

  private

  def connect
    @socket = open_endpoint(@endpoint, alpn: "http/1.1")
    @buffer = "".b
  end

  def request(path)
    @socket.write("GET #{path} HTTP/1.1\r\nHost: localhost\r\n\r\n")
    @buffer << @socket.readpartial(65_536) until (head_end = @buffer.index("\r\n\r\n"))
    length = @buffer[/content-length: (\d+)/i, 1].to_i
    total = head_end + 4 + length
    @buffer << @socket.readpartial(65_536) while @buffer.bytesize < total
    body = @buffer.byteslice(head_end + 4, length)
    closing = @buffer.byteslice(0, head_end).match?(/^connection: close/i)
    @buffer = @buffer.byteslice(total, @buffer.bytesize - total)
    if closing
      close
      connect
    end
    body
  end
end

class Http2Client
  def initialize(endpoint, window)
    @scheme = endpoint[:tls] ? "https" : "http"
    @client = Tana::Client.new(open_endpoint(endpoint, alpn: "h2"), timeout: 30.0)
    @client.start(window)
  end

  def get(path)
    response = @client.request("GET", path, [[":scheme", @scheme]])
    raise "status #{response.status} reset #{response.reset_code}" unless response.status == 200

    response.body
  end

  def close
    @client.close
  rescue IOError, SystemCallError
    nil
  end
end

# Drives up to `max_in_flight` concurrent HTTP/2 streams over a single connection.
class MultiplexHttp2Client
  def initialize(endpoint, window)
    @scheme = endpoint[:tls] ? "https" : "http"
    @window = window
    @client = Tana::Client.new(open_endpoint(endpoint, alpn: "h2"), timeout: 30.0)
    @client.start(window)
    @next_id = 1
    @conn_consumed = 0
  end

  def run(path, max_in_flight, seconds)
    stop = now + seconds
    times = []
    errors = 0
    in_flight = {}
    stream_consumed = {}
    pairs = [[":method", "GET"], [":scheme", @scheme], [":authority", "localhost"], [":path", path]]

    fill = lambda do
      while in_flight.size < max_in_flight && now < stop
        sid = @next_id
        @next_id += 2
        in_flight[sid] = now
        stream_consumed[sid] = 0
        @client.send_headers(sid, pairs, true)
      end
    end

    fill.call
    until in_flight.empty?
      type = @client.read_frame
      if type < 0
        errors += in_flight.size
        break
      end

      sid = @client.frame_stream_id
      flags = @client.frame_flags
      case type
      when Tana::HTTP2::Frame::HEADERS
        if (flags & Tana::HTTP2::Frame::FLAG_END_STREAM) != 0 && in_flight.key?(sid)
          started = in_flight.delete(sid)
          stream_consumed.delete(sid)
          times << ((now - started) * 1_000_000).round
          fill.call
        end
      when Tana::HTTP2::Frame::DATA
        len = @client.frame_payload.bytesize
        if len > 0
          @conn_consumed += len
          if @conn_consumed >= @window / 2
            out = String.new(encoding: Encoding::BINARY)
            Tana::HTTP2::Frame.write_window_update(out, 0, @conn_consumed)
            @client.write(out)
            @conn_consumed = 0
          end
          if stream_consumed.key?(sid)
            stream_consumed[sid] += len
            if stream_consumed[sid] >= @window / 2 && (flags & Tana::HTTP2::Frame::FLAG_END_STREAM) == 0
              out = String.new(encoding: Encoding::BINARY)
              Tana::HTTP2::Frame.write_window_update(out, sid, stream_consumed[sid])
              @client.write(out)
              stream_consumed[sid] = 0
            end
          end
        end
        if (flags & Tana::HTTP2::Frame::FLAG_END_STREAM) != 0 && in_flight.key?(sid)
          started = in_flight.delete(sid)
          stream_consumed.delete(sid)
          times << ((now - started) * 1_000_000).round
          fill.call
        end
      when Tana::HTTP2::Frame::RST_STREAM
        if in_flight.delete(sid)
          stream_consumed.delete(sid)
          errors += 1
          fill.call
        end
      else
        @client.handle
      end
    end
    [times, errors]
  ensure
    @client.close
  end
end

# Samples the server process with stackprof until SIGTERM.
def profile(file)
  require "stackprof"
  reader, writer = IO.pipe
  Signal.trap("TERM") { writer.write_nonblock("x") }
  StackProf.start(mode: :cpu, interval: 200, raw: false)
  reader.read(1)
  StackProf.stop
  File.open(file, "w") { |out| StackProf::Report.new(StackProf.results).print_text(false, 45, nil, nil, nil, nil, out) }
  exit!(0)
end

def parse_args(argv)
  opts = {
    kind: nil,
    seconds: 4.0,
    window: (ENV["TANA_BENCH_WINDOW"] || "2147483647").to_i,
    paths: (ENV["TANA_BENCH_PATHS"] || "/small,/2k,/100k,/sleep").split(","),
    concurrency: (ENV["TANA_BENCH_CONCURRENCY"] || "1,16,64").split(",").map(&:to_i),
    h2_mode: ENV["TANA_BENCH_H2_MODE"] || "multi",
    tcp: false,
    tls: ENV["TANA_BENCH_TLS"] == "1",
    handshakes: (ENV["TANA_BENCH_HANDSHAKES"] || "200").to_i,
    runs: (ENV["TANA_BENCH_RUNS"] || "1").to_i,
    warmup: (ENV["TANA_BENCH_WARMUP"] || "1").to_f,
    baseline: ENV["TANA_BENCH_BASELINE"],
    tolerance: (ENV["TANA_BENCH_TOLERANCE"] || "15").to_f,
    workers: (ENV["TANA_BENCH_WORKERS"] || "1").to_i,
    threads: (ENV["TANA_BENCH_THREADS"] || "16").to_i,
    db_pool: ENV["TANA_BENCH_DB_POOL"] ? ENV["TANA_BENCH_DB_POOL"].to_i : nil,
    json_path: ENV["TANA_BENCH_JSON"],
  }
  args = argv.dup
  positional = []
  until args.empty?
    arg = args.shift
    case arg
    when "--h2-mode" then opts[:h2_mode] = args.shift || abort("--h2-mode requires multi|single|both")
    when "--tcp" then opts[:tcp] = true
    when "--tls" then opts[:tls] = true
    when "--handshakes" then opts[:handshakes] = args.shift.to_i
    when "--runs" then opts[:runs] = args.shift.to_i
    when "--warmup" then opts[:warmup] = args.shift.to_f
    when "--baseline" then opts[:baseline] = args.shift
    when "--tolerance" then opts[:tolerance] = args.shift.to_f
    when "--workers" then opts[:workers] = args.shift.to_i
    when "--threads" then opts[:threads] = args.shift.to_i
    when "--db-pool" then opts[:db_pool] = args.shift.to_i
    when "--paths" then opts[:paths] = (args.shift || "").split(",")
    when "--concurrency" then opts[:concurrency] = (args.shift || "").split(",").map(&:to_i)
    when "--json" then opts[:json_path] = args.shift
    else
      positional << arg
    end
  end
  opts[:kind] = positional[0] || abort("usage: ruby -Ilib bench/throughput.rb KIND [seconds] [--h2-mode multi|single|both] [--tls] [--runs N] [--workers N] [--threads N] [--db-pool N] [--json PATH]")
  opts[:seconds] = positional[1].to_f if positional[1]
  if opts[:kind].end_with?("-tls")
    opts[:tls] = true
    opts[:kind] = opts[:kind].delete_suffix("-tls")
  end
  opts[:tcp] = true if opts[:tls]
  abort "--tcp and --tls require a Tana or Rails server" if opts[:tcp] && %w[puma falcon].include?(opts[:kind])
  opts[:db_pool] ||= opts[:threads]
  abort("invalid --h2-mode #{opts[:h2_mode]} (expected multi, single, or both)") unless %w[multi single both].include?(opts[:h2_mode])
  abort("invalid --runs #{opts[:runs]}") if opts[:runs] < 1
  opts
end

# The rows that are worse than the baseline row of the same path, mode
# and concurrency: errors, req/s below or CPU per request above the
# tolerance, or one more object per request. Latency is reported and
# not judged: p99 of a short run varies more than the tolerance.
def regressions(baseline, rows, tolerance)
  lines = []
  rows.each do |row|
    name = "#{row["path"]} #{row["h2_mode"]} c#{row["concurrency"]}"
    base = baseline.find { |one| %w[path h2_mode concurrency].all? { |key| one[key] == row[key] } }
    if base.nil?
      lines << "#{name}: no baseline row"
      next
    end
    lines << "#{name}: #{row["errors"]} errors" if row["errors"] > 0
    floor = base["rps"] * (1.0 - (tolerance / 100.0))
    lines << format("%s: %.0f req/s is below %.0f (baseline %.0f)", name, row["rps"], floor, base["rps"]) if row["rps"] < floor
    ceiling = base["cpu_us_per_req"] * (1.0 + (tolerance / 100.0))
    lines << format("%s: %.1f CPU us per request is above %.1f (baseline %.1f)", name, row["cpu_us_per_req"], ceiling, base["cpu_us_per_req"]) if row["cpu_us_per_req"] > ceiling
    next unless base["objects_per_req"] && row["objects_per_req"]

    if row["objects_per_req"] > base["objects_per_req"] + 1.0
      lines << format("%s: %.1f objects per request, baseline %.1f", name, row["objects_per_req"], base["objects_per_req"])
    end
  end
  lines
end

def start_server(opts, socket_path, port_file, db_path, tls_bundle)
  kind = opts[:kind]
  if File.executable?(kind)
    return Process.spawn(kind, socket_path, out: File::NULL) unless opts[:tcp]

    args = [kind, "--tcp", port_file, opts[:threads].to_s]
    if tls_bundle
      %i[chain key].each do |part|
        path = "#{port_file}.#{part}"
        File.write(path, tls_bundle.fetch(part))
        args << path
      end
    end
    return Process.spawn(*args, out: File::NULL)
  end

  fork do
    config = nil
    app = nil
    reactor_mode = false
    http1_server = false

    case kind
    when "tana"
      require "tana/server"
      require_relative "throughput_server"
      app = ThroughputApp.new
    when "tana-rack"
      require "tana/rack"
      require "tana/server"
      app = Tana::Rack::Adapter.new(RACK_APP)
    when "tana-http1"
      require "tana/server"
      require "tana/server/http1"
      require_relative "throughput_server"
      app = ThroughputApp.new
      http1_server = true
    when "tana-http1-rack"
      require "tana/rack"
      require "tana/server"
      require "tana/server/http1"
      app = Tana::Rack::Adapter.new(RACK_APP)
      http1_server = true
    when "tana-reactor", "tana-reactor-h1"
      require "tana/server/reactor"
      require_relative "throughput_server"
      app = ThroughputApp.new
      reactor_mode = true
      http1_server = (kind == "tana-reactor-h1")
    when "tana-reactor-rack", "tana-reactor-h1-rack"
      require "tana/rack"
      require "tana/server/reactor"
      app = Tana::Rack::Adapter.new(RACK_APP)
      reactor_mode = true
      http1_server = (kind == "tana-reactor-h1-rack")
    when "rails-threaded"
      require "tana/rack"
      require "tana/server"
      app = Tana::Rack::Adapter.new(build_rails_ar_app(db_path, opts[:db_pool]))
    when "rails-reactor"
      require "tana/rack"
      require "tana/server/reactor"
      app = Tana::Rack::Adapter.new(build_rails_ar_app(db_path, opts[:db_pool]))
      reactor_mode = true
    when "puma"
      require "puma"
      require "puma/server"
      require "puma/log_writer"
      server = Puma::Server.new(RACK_APP, nil, min_threads: opts[:threads], max_threads: opts[:threads], log_writer: Puma::LogWriter.null)
      server.add_unix_listener(socket_path)
      server.run.join
      exit!(0)
    when "falcon"
      require "falcon"
      require "async/http/endpoint"
      require "io/endpoint/unix_endpoint"
      Sync do
        endpoint = Async::HTTP::Endpoint.parse("http://localhost", IO::Endpoint.unix(socket_path))
        Falcon::Server.new(Falcon::Server.middleware(RACK_APP, cache: false), endpoint).run.wait
      end
      exit!(0)
    else
      abort "unknown server #{kind}"
    end

    config = Tana::Server::Config.new
    config.max_threads = opts[:threads]
    config.protocol = http1_server ? :h1 : :h2

    tls_ctx = nil
    if opts[:tls]
      require "tana/server/tls"
      tls_ctx = Tana::Server::TLS.context(tls_bundle[:chain], tls_bundle[:key], protocol: http1_server ? :h1 : :h2)
    end

    if opts[:workers] > 1
      require "tana/server/cluster"
      cluster = Tana::Server::Cluster.new(
        workers: opts[:workers],
        app: app,
        config: config,
        reactor: reactor_mode,
        preload: true,
        notify_file: port_file,
      )
      if opts[:tls]
        port = cluster.listen_tls("127.0.0.1", 0, tls_ctx)
        File.write("#{port_file}.port", port.to_s)
      elsif opts[:tcp]
        port = cluster.listen_tcp("127.0.0.1", 0)
        File.write("#{port_file}.port", port.to_s)
      else
        cluster.listen_unix(socket_path)
      end
      exit!(cluster.run)
    end

    server =
      if reactor_mode
        Tana::Server::Reactor.new(app, config)
      else
        srv = Tana::Server.new(app, config)
        if http1_server
          require "tana/server/http1"
          Tana::Server::HTTP1.enable(srv)
        end
        srv
      end

    if opts[:tls]
      port =
        if reactor_mode
          server.listen_tls("127.0.0.1", 0, tls_ctx)
        else
          Tana::Server::TLS.listen(server, "127.0.0.1", 0, tls_ctx)
        end
    elsif opts[:tcp]
      port = server.listen_tcp("127.0.0.1", 0)
    else
      server.listen_unix(socket_path)
    end
    server.start
    File.write("#{port_file}.port", port.to_s) if opts[:tcp]
    File.write(port_file, "READY=1\n")
    profile(ENV["TANA_BENCH_PROFILE"]) if ENV["TANA_BENCH_PROFILE"]
    sleep
  end
end

def run_fresh_connections(http2, endpoint, window, count)
  times = []
  errors = 0
  started_all = now
  count.times do
    started = now
    client = nil
    begin
      client = http2 ? Http2Client.new(endpoint, window) : Http1Client.new(endpoint)
      client.get("/small")
      times << ((now - started) * 1_000_000).round
    rescue StandardError
      errors += 1
    ensure
      client&.close
    end
  end
  elapsed = now - started_all
  times.sort!
  {
    count: times.length,
    errors: errors,
    per_second: elapsed > 0.0 ? times.length / elapsed : 0.0,
    p50_ms: times.empty? ? 0.0 : times[times.length / 2] / 1000.0,
    p99_ms: times.empty? ? 0.0 : times[(times.length * 0.99).floor] / 1000.0,
  }
end

def load_multi(http2, endpoint, window, path, connections, seconds, out)
  stop = now + seconds
  threads = Array.new(connections) do
    Thread.new do
      local_times = []
      local_errors = 0
      client = nil
      begin
        client = http2 ? Http2Client.new(endpoint, window) : Http1Client.new(endpoint)
        while (started = now) < stop
          begin
            client.get(path)
            local_times << ((now - started) * 1_000_000).round
          rescue StandardError
            local_errors += 1
          end
        end
      rescue StandardError
        local_errors += 1
      ensure
        client&.close
      end
      [local_times, local_errors]
    end
  end
  times = []
  errors = 0
  threads.each do |t|
    lt, le = t.value
    times.concat(lt)
    errors += le
  end
  out.write([errors].pack("L") + times.pack("L*"))
end

def run_load_cell(http2, mode, endpoint, window, path, concurrency, seconds)
  if http2 && mode == "single"
    client = MultiplexHttp2Client.new(endpoint, window)
    times, errors = client.run(path, concurrency, seconds)
    times.sort!
    return [times, errors]
  end

  processes = concurrency < 4 ? concurrency : 4
  processes = 1 if processes < 1
  base = concurrency / processes
  extra = concurrency % processes
  pids = []
  readers = Array.new(processes) do |idx|
    conns = base + (idx < extra ? 1 : 0)
    reader, writer = IO.pipe
    pids << fork do
      reader.close
      load_multi(http2, endpoint, window, path, conns, seconds, writer)
      writer.close
      exit!(0)
    end
    writer.close
    reader
  end
  times = []
  errors = 0
  readers.each do |reader|
    data = reader.read
    reader.close
    next if data.nil? || data.bytesize < 4

    errors += data.byteslice(0, 4).unpack1("L")
    times.concat(data.byteslice(4, data.bytesize - 4).unpack("L*"))
  end
  pids.each { |pid| Process.waitpid(pid) }
  times.sort!
  [times, errors]
end

def tree_cpu_us(root_pid)
  pids, = Tana::CLI::Tune.tree_pids(root_pid)
  return 0.0 if pids.nil? || pids.empty?

  out = IO.popen(["ps", "-o", "cputime=", "-p", pids.join(",")], err: File::NULL, &:read)
  return 0.0 unless $?.success? && out

  total = 0.0
  out.each_line do |line|
    parts = line.strip.split(":")
    next if parts.length < 2

    mins = parts[-2].to_i
    secs = parts[-1].to_f
    hours = parts.length >= 3 ? parts[-3].to_i : 0
    total += ((hours * 3600) + (mins * 60) + secs) * 1_000_000.0
  end
  total
end

if $PROGRAM_NAME == __FILE__
  opts = parse_args(ARGV)
  kind = opts[:kind]
  http2 = %w[tana tana-rack tana-reactor tana-reactor-rack rails-threaded rails-reactor].include?(kind) || File.executable?(kind)
  modes =
    if http2
      opts[:h2_mode] == "both" ? %w[multi single] : [opts[:h2_mode]]
    else
      ["multi"]
    end

  dir = Dir.mktmpdir("tana-throughput")
  socket_path = File.join(dir, "server.sock")
  ready_file = File.join(dir, "ready")
  db_path = File.join(dir, "bench.sqlite3")
  tls_bundle = opts[:tls] ? generate_self_signed_tls : nil

  pid = start_server(opts, socket_path, ready_file, db_path, tls_bundle)
  at_exit do
    Tana::CLI::Tune.stop_pid(pid) if pid
    FileUtils.remove_entry(dir) if Dir.exist?(dir)
  end
  deadline = now + 15.0
  until now > deadline
    if Process.waitpid(pid, Process::WNOHANG)
      pid = nil
      abort "the server exited early"
    end
    if opts[:tcp]
      break if File.exist?("#{ready_file}.port") && File.exist?(ready_file) && !File.read(ready_file).empty?
    elsif File.executable?(kind) || kind == "puma" || kind == "falcon"
      break if File.socket?(socket_path)
    elsif File.socket?(socket_path) && File.exist?(ready_file) && !File.read(ready_file).empty?
      break
    end
    sleep(0.05)
  end

  endpoint =
    if opts[:tcp]
      abort "the TCP server did not start" unless File.exist?("#{ready_file}.port")
      { tls: opts[:tls], host: "127.0.0.1", port: File.read("#{ready_file}.port").to_i }
    else
      abort "the server did not start" unless File.socket?(socket_path)
      { tls: false, unix: socket_path }
    end

  probe = http2 ? Http2Client.new(endpoint, opts[:window]) : Http1Client.new(endpoint)
  gc = !File.executable?(kind) && opts[:workers] == 1
  idle_rss = Tana::CLI::Tune.tree_rss_mb(pid)
  idle_fp = Tana::CLI::Tune.tree_footprint_mb(pid)

  server_mode = kind.include?("reactor") ? "reactor" : "threaded"
  meta = {
    kind: kind,
    ruby: RUBY_DESCRIPTION,
    transport: opts[:tcp] ? "tcp" : "unix",
    protocol: http2 ? "HTTP/2" : "HTTP/1.1",
    tls: opts[:tls],
    mode: server_mode,
    workers: opts[:workers],
    threads: server_mode == "threaded" ? opts[:threads] : 0,
    db_pool: kind.start_with?("rails-") ? opts[:db_pool] : nil,
    runs: opts[:runs],
    warmup: opts[:warmup],
    seconds: opts[:seconds],
    idle_rss_mb: idle_rss&.round(1),
    idle_footprint_mb: idle_fp&.round(1),
  }

  header = [
    kind,
    RUBY_DESCRIPTION,
    "#{meta[:protocol]}#{opts[:tls] ? "+TLS1.3" : ""} over #{meta[:transport]}",
    "mode=#{server_mode}",
    "workers=#{opts[:workers]}",
  ]
  header << "threads=#{opts[:threads]}" if server_mode == "threaded"
  header << "db_pool=#{opts[:db_pool]}" if meta[:db_pool]
  header << "runs=#{opts[:runs]}" if opts[:runs] > 1
  puts header.join(", ")
  puts format(
    "idle memory: rss=%s MB, footprint=%s MB",
    idle_rss ? idle_rss.round(1) : "-",
    idle_fp ? idle_fp.round(1) : "-",
  )

  handshake_result = nil
  if opts[:tcp] && opts[:handshakes] > 0
    handshake_result = run_fresh_connections(http2, endpoint, opts[:window], opts[:handshakes])
    puts format(
      "%s + GET: %d completed, %.0f/s, p50=%.2f ms, p99=%.2f ms, errors=%d",
      opts[:tls] ? "TLS" : "TCP", handshake_result[:count], handshake_result[:per_second],
      handshake_result[:p50_ms], handshake_result[:p99_ms], handshake_result[:errors],
    )
  end

  if opts[:runs] > 1
    puts format(
      "%-8s %-6s %5s %9s %9s %6s %8s %8s %6s %9s %10s %7s %7s",
      "path", "h2", "conc", "requests", "req/s", "cv%", "p50 ms", "p99 ms", "errors", "obj/req", "cpu us/r", "rss MB", "fp MB",
    )
  else
    puts format(
      "%-8s %-6s %5s %9s %9s %8s %8s %6s %9s %10s %7s %7s",
      "path", "h2", "conc", "requests", "req/s", "p50 ms", "p99 ms", "errors", "obj/req", "cpu us/r", "rss MB", "fp MB",
    )
  end

  rows = []
  opts[:paths].each do |path|
    modes.each do |mode|
      opts[:concurrency].each do |concurrency|
        rps_runs = []
        p50_runs = []
        p99_runs = []
        obj_runs = []
        cpu_runs = []
        total_requests = 0
        total_errors = 0

        run_load_cell(http2, mode, endpoint, opts[:window], path, concurrency, opts[:warmup]) if opts[:warmup] > 0.0
        opts[:runs].times do
          before = gc ? probe.get("/gc").split.map(&:to_i) : [0, tree_cpu_us(pid)]
          started = now
          times, errors = run_load_cell(http2, mode, endpoint, opts[:window], path, concurrency, opts[:seconds])
          elapsed = now - started
          after = gc ? probe.get("/gc").split.map(&:to_i) : [0, tree_cpu_us(pid)]

          n = times.length
          total_requests += n
          total_errors += errors
          rps_runs << (elapsed > 0.0 ? n / elapsed : 0.0)
          p50_runs << (n > 0 ? times[n / 2] / 1000.0 : 0.0)
          p99_runs << (n > 0 ? times[(n * 0.99).floor] / 1000.0 : 0.0)
          obj_runs << (n > 0 ? (after[0] - before[0]).fdiv(n) : 0.0)
          cpu_runs << (n > 0 ? (after[1] - before[1]).fdiv(n) : 0.0)
        end

        rss_mb = Tana::CLI::Tune.tree_rss_mb(pid)
        fp_mb = Tana::CLI::Tune.tree_footprint_mb(pid)
        med_rps = Tana::CLI::Tune.median(rps_runs)
        cv = Tana::CLI::Tune.coefficient_of_variation(rps_runs)
        med_p50 = Tana::CLI::Tune.median(p50_runs)
        med_p99 = Tana::CLI::Tune.median(p99_runs)
        med_obj = Tana::CLI::Tune.median(obj_runs)
        med_cpu = Tana::CLI::Tune.median(cpu_runs)

        rss_s = rss_mb ? format("%7.1f", rss_mb) : format("%7s", "-")
        fp_s = fp_mb ? format("%7.1f", fp_mb) : format("%7s", "-")
        obj_s = gc ? format("%9.1f", med_obj) : format("%9s", "-")
        cpu_s = format("%10.1f", med_cpu)

        if opts[:runs] > 1
          cv_s = cv ? format("%5.1f%%", cv) : format("%6s", "-")
          puts format(
            "%-8s %-6s %5d %9d %9.0f %s %8.2f %8.2f %6d %s %s %s %s",
            path, mode, concurrency, total_requests, med_rps, cv_s, med_p50, med_p99, total_errors, obj_s, cpu_s, rss_s, fp_s,
          )
        else
          puts format(
            "%-8s %-6s %5d %9d %9.0f %8.2f %8.2f %6d %s %s %s %s",
            path, mode, concurrency, total_requests, med_rps, med_p50, med_p99, total_errors, obj_s, cpu_s, rss_s, fp_s,
          )
        end

        rows << {
          path: path,
          h2_mode: mode,
          concurrency: concurrency,
          requests: total_requests,
          errors: total_errors,
          rps: med_rps.round(1),
          rps_runs: rps_runs.map { |v| v.round(1) },
          rps_cv: cv&.round(2),
          p50_ms: med_p50.round(3),
          p99_ms: med_p99.round(3),
          objects_per_req: gc ? med_obj.round(1) : nil,
          cpu_us_per_req: med_cpu.round(1),
          rss_mb: rss_mb&.round(1),
          footprint_mb: fp_mb&.round(1),
        }
      end
    end
  end

  if opts[:json_path]
    payload = { metadata: meta, handshakes: opts[:tls] ? handshake_result : nil, fresh_connections: handshake_result, results: rows }
    File.write(opts[:json_path], "#{JSON.pretty_generate(payload)}\n")
  end

  probe.close
  return unless opts[:baseline]

  lines = regressions(JSON.parse(File.read(opts[:baseline])).fetch("results"), JSON.parse(JSON.generate(rows)), opts[:tolerance])
  if lines.empty?
    puts "no regression against #{opts[:baseline]} (tolerance #{opts[:tolerance]}%)"
  else
    puts lines
    exit(1)
  end
end
