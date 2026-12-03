# Splits the latency of bench/latency.rb into its thread hand-overs, and
# measures the health path under the same load.
#
#   ruby -Ilib bench/hops.rb [seconds per run]
#
# For each probe request the server records when the reader thread read
# the request, when the app thread started, when the app had handed the
# response to the engine, and when the writer thread had written the
# bytes. The probe process records when it sent the request and when it
# had the response. CLOCK_MONOTONIC is the same clock in both processes.

require "tmpdir"
require "tana/server"
require "tana/client"

CPU_SECONDS = (ENV["TANA_BENCH_CPU_MS"] || "5").to_f / 1000.0
RECORDS = []
RECORDS_MUTEX = Mutex.new

def now
  Process.clock_gettime(Process::CLOCK_MONOTONIC)
end

class BenchApp
  def call(request, response)
    if request.path == "/cpu"
      stop = Process.clock_gettime(Process::CLOCK_THREAD_CPUTIME_ID) + CPU_SECONDS
      n = 0
      n += 1 while Process.clock_gettime(Process::CLOCK_THREAD_CPUTIME_ID) < stop
      response.deliver(n.to_s)
    else
      response.deliver("ok")
      Thread.current[:bench_done] = now
    end
  end
end

# Records the time each socket write of a connection completed.
module TraceIO
  def bench_writes
    @bench_writes ||= []
  end

  def write(bytes)
    result = super
    bench_writes << now
    result
  end
end

module TraceServer
  def accepted(io, peer_address)
    io.extend(TraceIO)
    super
  end
end

module TraceSession
  def run(transport)
    probe = transport.fields.get(Tana::HTTP2::FieldName::PATH) == "/fast"
    started = now
    super
  ensure
    if probe
      record = [transport.started_at, started, Thread.current[:bench_done], @io]
      RECORDS_MUTEX.synchronize { RECORDS << record }
    end
  end
end

Tana::Server.prepend(TraceServer)
Tana::Server::Session.prepend(TraceSession)

def percentile(sorted, fraction)
  sorted[((sorted.length - 1) * fraction).round]
end

# Runs in the load process. Writes one line per probe: the path, the
# send time and the receive time.
IDLE = (ENV["TANA_BENCH_IDLE"] || "0").to_i

def load(path, busy, seconds, out)
  idle = Array.new(IDLE) { Tana::Client.unix(path, timeout: 30.0).tap(&:start) }
  stop = now + seconds
  workers = Array.new(busy) do
    Thread.new do
      client = Tana::Client.unix(path, timeout: 30.0)
      client.start
      client.request("GET", "/cpu") while now < stop
    end
  end
  fast = Tana::Client.unix(path, timeout: 30.0)
  fast.start
  health = Tana::Client.unix(path, timeout: 30.0)
  health.start
  while now < stop
    [[fast, "/fast"], [health, "/up"]].each do |client, target|
      sent = now
      response = client.request("GET", target)
      raise "probe #{target} status #{response.status}" unless response.status == 200

      out.puts "#{target} #{sent} #{now}"
      sleep 0.005
    end
  end
  workers.each(&:join)
  idle.each(&:close)
end

def mean(values)
  values.sum / values.length
end

def report(busy, lines)
  fast = lines.select { |line| line[0] == "/fast" }
  health = lines.select { |line| line[0] == "/up" }.map { |line| (line[2] - line[1]) * 1000.0 }.sort
  records = RECORDS_MUTEX.synchronize { RECORDS.dup.sort_by { |record| record[0] } }
  count = [fast.length, records.length].min
  hops = Array.new(5) { [] }
  count.times do |i|
    _, sent, received = fast[i]
    read, started, done, io = records[i]
    written = io.bench_writes.find { |time| time >= done } || done
    [read - sent, started - read, done - started, written - done, received - written].each_with_index do |seconds, hop|
      hops[hop] << seconds * 1000.0
    end
  end
  totals = fast.map { |line| (line[2] - line[1]) * 1000.0 }.sort
  puts format(
    "  busy %d: /fast p50 %7.2f ms over %d probes = reader %7.2f + app thread %7.2f + app %5.2f + writer %7.2f + client %5.2f (means)",
    busy, percentile(totals, 0.5), count, *hops.map { |values| mean(values) },
  )
  puts format("          /up   p50 %7.2f ms, p99 %7.2f ms over %d probes", percentile(health, 0.5), percentile(health, 0.99), health.length)
end

seconds = (ARGV[0] || "5").to_f
dir = Dir.mktmpdir("tana-bench")
path = File.join(dir, "tana.sock")
puts "#{RUBY_DESCRIPTION}, #{(CPU_SECONDS * 1000).round} ms of CPU per /cpu request, timeslice #{ENV["RUBY_THREAD_TIMESLICE"] || "default"}"
[3, 5].each do |threads|
  config = Tana::Server::Config.new
  config.max_threads = threads + 1
  config.health_path = "/up"
  server = Tana::Server.new(BenchApp.new, config)
  server.listen_unix(path)
  server.start
  [0, threads].each do |busy|
    RECORDS_MUTEX.synchronize { RECORDS.clear }
    reader, writer = IO.pipe
    pid = fork do
      reader.close
      load(path, busy, seconds, writer)
      exit!(0)
    end
    writer.close
    lines = reader.read.lines.map { |line| line.split.then { |target, sent, received| [target, sent.to_f, received.to_f] } }
    Process.wait(pid)
    report(busy, lines)
  end
  server.stop(1.0)
end
FileUtils.remove_entry(dir)
