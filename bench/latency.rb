# Measures the latency of a small request while CPU-bound requests run
# on the app threads, under CRuby (build step 4 of the design).
#
#   ruby -Ilib bench/latency.rb [seconds per run]
#
# The server and the load run in separate processes. The load has
# `busy` connections that each repeat GET /cpu (5 ms of Ruby work, or
# TANA_BENCH_CPU_MS), and one probe connection that sends GET /fast
# every 5 ms and records the time to the response. TANA_BENCH_IDLE is a
# count of further connections that stay open with no request.

require "tmpdir"
require "tana/server"
require "tana/client"

class BenchApp
  def call(request, response)
    if request.path == "/cpu"
      stop = Process.clock_gettime(Process::CLOCK_THREAD_CPUTIME_ID) + CPU_SECONDS
      n = 0
      n += 1 while Process.clock_gettime(Process::CLOCK_THREAD_CPUTIME_ID) < stop
      response.deliver(n.to_s)
    else
      response.deliver("ok")
    end
  end
end

CPU_SECONDS = (ENV["TANA_BENCH_CPU_MS"] || "5").to_f / 1000.0

def percentile(sorted, fraction)
  sorted[((sorted.length - 1) * fraction).round]
end

IDLE = (ENV["TANA_BENCH_IDLE"] || "0").to_i

def load(path, busy, seconds)
  idle = Array.new(IDLE) { Tana::Client.unix(path, timeout: 30.0).tap(&:start) }
  stop = Process.clock_gettime(Process::CLOCK_MONOTONIC) + seconds
  workers = Array.new(busy) do
    Thread.new do
      client = Tana::Client.unix(path, timeout: 30.0)
      client.start
      count = 0
      while Process.clock_gettime(Process::CLOCK_MONOTONIC) < stop
        client.request("GET", "/cpu")
        count += 1
      end
      count
    end
  end
  probe = Tana::Client.unix(path, timeout: 30.0)
  probe.start
  times = []
  while Process.clock_gettime(Process::CLOCK_MONOTONIC) < stop
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    response = probe.request("GET", "/fast")
    raise "probe status #{response.status} reset #{response.reset_code}" unless response.status == 200

    times << (Process.clock_gettime(Process::CLOCK_MONOTONIC) - started) * 1000.0
    sleep 0.005
  end
  cpu = workers.sum(&:value)
  idle.each(&:close)
  times.sort!
  format(
    "busy %d: %5d cpu requests, %4d probes, p50 %7.2f ms, p90 %7.2f ms, p99 %7.2f ms, max %7.2f ms",
    busy, cpu, times.length, percentile(times, 0.5), percentile(times, 0.9), percentile(times, 0.99), times.last,
  )
end

seconds = (ARGV[0] || "5").to_f
dir = Dir.mktmpdir("tana-bench")
path = File.join(dir, "tana.sock")
puts "#{RUBY_DESCRIPTION}"
[3, 5].each do |threads|
  config = Tana::Server::Config.new
  config.max_threads = threads + 1
  server = Tana::Server.new(BenchApp.new, config)
  server.listen_unix(path)
  server.start
  puts "pool of #{threads} app threads for /cpu, plus one for the probe"
  [0, threads].each do |busy|
    reader, writer = IO.pipe
    pid = fork do
      reader.close
      writer.puts load(path, busy, seconds)
      exit!(0)
    end
    writer.close
    puts "  #{reader.read}"
    Process.wait(pid)
    counters = server.counters
    reader = counters.event("dispatch.reader")
    pool = counters.event("dispatch.pool")
    puts "    requests run by the thread that read them: #{reader}, given to another thread: #{pool}" if reader + pool > 0
  end
  server.stop(1.0)
end
FileUtils.remove_entry(dir)
