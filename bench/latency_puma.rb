# The measurement of bench/latency.rb against Puma, as a baseline for a
# threaded CRuby server: the latency of a small request while CPU-bound
# requests run on the other threads.
#
#   ruby bench/latency_puma.rb [seconds per run]
#
# Puma runs in this process with a Rack app, over HTTP/1.1 with
# keep-alive on a UNIX socket. The load runs in a child process.

require "socket"
require "tmpdir"
require "puma"
require "puma/server"
require "puma/log_writer"

CPU_SECONDS = (ENV["TANA_BENCH_CPU_MS"] || "5").to_f / 1000.0

APP = lambda do |env|
  if env["PATH_INFO"] == "/cpu"
    stop = Process.clock_gettime(Process::CLOCK_THREAD_CPUTIME_ID) + CPU_SECONDS
    n = 0
    n += 1 while Process.clock_gettime(Process::CLOCK_THREAD_CPUTIME_ID) < stop
    [200, { "content-length" => n.to_s.bytesize.to_s }, [n.to_s]]
  else
    [200, { "content-length" => "2" }, ["ok"]]
  end
end

# A keep-alive HTTP/1.1 client for responses with content-length.
class Client
  def initialize(path)
    @socket = UNIXSocket.new(path)
    @buffer = "".b
  end

  def get(path)
    @socket.write("GET #{path} HTTP/1.1\r\nHost: localhost\r\n\r\n")
    @buffer << @socket.readpartial(4096) until (head_end = @buffer.index("\r\n\r\n"))
    length = @buffer[/content-length: (\d+)/i, 1].to_i
    total = head_end + 4 + length
    @buffer << @socket.readpartial(4096) while @buffer.bytesize < total
    status = @buffer[9, 3].to_i
    @buffer = @buffer.byteslice(total, @buffer.bytesize - total)
    status
  end
end

def percentile(sorted, fraction)
  sorted[((sorted.length - 1) * fraction).round]
end

def load(path, busy, seconds)
  stop = Process.clock_gettime(Process::CLOCK_MONOTONIC) + seconds
  workers = Array.new(busy) do
    Thread.new do
      client = Client.new(path)
      count = 0
      while Process.clock_gettime(Process::CLOCK_MONOTONIC) < stop
        client.get("/cpu")
        count += 1
      end
      count
    end
  end
  probe = Client.new(path)
  times = []
  while Process.clock_gettime(Process::CLOCK_MONOTONIC) < stop
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    raise "probe failed" unless probe.get("/fast") == 200

    times << (Process.clock_gettime(Process::CLOCK_MONOTONIC) - started) * 1000.0
    sleep 0.005
  end
  cpu = workers.sum(&:value)
  times.sort!
  format(
    "busy %d: %5d cpu requests, %4d probes, p50 %7.2f ms, p90 %7.2f ms, p99 %7.2f ms, max %7.2f ms",
    busy, cpu, times.length, percentile(times, 0.5), percentile(times, 0.9), percentile(times, 0.99), times.last,
  )
end

seconds = (ARGV[0] || "5").to_f
dir = Dir.mktmpdir("puma-bench")
path = File.join(dir, "puma.sock")
puts "#{RUBY_DESCRIPTION}, Puma #{Puma::Const::PUMA_VERSION}"
[3, 5].each do |threads|
  server = Puma::Server.new(APP, nil, min_threads: threads + 1, max_threads: threads + 1, log_writer: Puma::LogWriter.null)
  server.add_unix_listener(path)
  server.run
  puts "#{threads + 1} Puma threads: #{threads} for /cpu, plus one for the probe"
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
  end
  server.stop(true)
  File.unlink(path) if File.exist?(path)
end
FileUtils.remove_entry(dir)
