# Measures requests per second and latency of a server under load.
#
#   ruby -Ilib bench/throughput.rb tana|tana-rack|tana-http1|tana-http1-rack|tana-reactor|tana-reactor-rack|tana-reactor-h1|tana-reactor-h1-rack|puma|falcon|BINARY [seconds per run]
#
# The server runs in its own process with 16 app threads (Falcon: one
# process with fibers). The load runs in up to 4 further processes with
# one connection per unit of concurrency, each connection sending one
# request after the other: HTTP/2 with prior knowledge to Tana and
# HTTP/1.1 with keep-alive to Puma and Falcon. BINARY is a server
# program that takes the path of a UNIX socket, such as the Spinel
# build of bench/throughput_server.rb.
#
# Paths: /small (2 bytes), /2k, /100k, /sleep (5 ms sleep, then 2
# bytes), /gc (the count of objects the server process has allocated
# and its CPU time in microseconds).
# The clients are Ruby and differ by protocol, so compare the servers
# with that in mind: the HTTP/2 client does more work per request.

require "socket"
require "tmpdir"
require "tana/client"

THREADS = 16
# The HTTP/2 receive window of the load clients. nginx advertises
# 2**31-1, and HAProxy 16384 for a stream.
WINDOW = (ENV["TANA_BENCH_WINDOW"] || "2147483647").to_i
PATHS = (ENV["TANA_BENCH_PATHS"] || "/small,/2k,/100k,/sleep").split(",").freeze
CONCURRENCY = (ENV["TANA_BENCH_CONCURRENCY"] || "1,16,64").split(",").map(&:to_i).freeze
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

# A keep-alive HTTP/1.1 client for responses with content-length. Opens
# a new connection when the server closed the connection, as Puma does
# after a count of requests.
class Http1Client
  def initialize(path)
    @path = path
    connect
  end

  def get(path)
    attempts = 0
    begin
      attempts += 1
      request(path)
    rescue EOFError, Errno::EPIPE, Errno::ECONNRESET, Errno::ENOTCONN
      raise if attempts > 2

      @socket.close
      connect
      retry
    end
  end

  private

  def connect
    @socket = UNIXSocket.new(@path)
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
      @socket.close
      connect
    end
    body
  end
end

class Http2Client
  def initialize(path)
    @client = Tana::Client.unix(path, timeout: 30.0)
    @client.start(WINDOW)
  end

  def get(path)
    response = @client.request("GET", path)
    raise "status #{response.status} reset #{response.reset_code}" unless response.status == 200

    response.body
  end
end

# Samples the server process with stackprof until the process gets
# SIGTERM, then writes the report to the named file.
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

def start_server(kind, socket)
  if File.executable?(kind)
    return Process.spawn(kind, socket, out: File::NULL)
  end

  fork do
    case kind
    when "tana"
      require "tana/server"
      require_relative "throughput_server"
      config = Tana::Server::Config.new
      config.max_threads = THREADS
      server = Tana::Server.new(ThroughputApp.new, config)
      server.listen_unix(socket)
      server.start
      profile(ENV["TANA_BENCH_PROFILE"]) if ENV["TANA_BENCH_PROFILE"]
      sleep
    when "tana-rack"
      require "tana/rack"
      require "tana/server"
      config = Tana::Server::Config.new
      config.max_threads = THREADS
      server = Tana::Server.new(Tana::Rack::Adapter.new(RACK_APP), config)
      server.listen_unix(socket)
      server.start
      profile(ENV["TANA_BENCH_PROFILE"]) if ENV["TANA_BENCH_PROFILE"]
      sleep
    when "tana-http1"
      require "tana/server"
      require "tana/server/http1"
      require_relative "throughput_server"
      config = Tana::Server::Config.new
      config.max_threads = THREADS
      server = Tana::Server.new(ThroughputApp.new, config)
      Tana::Server::HTTP1.enable(server)
      server.listen_unix(socket)
      server.start
      profile(ENV["TANA_BENCH_PROFILE"]) if ENV["TANA_BENCH_PROFILE"]
      sleep
    when "tana-http1-rack"
      require "tana/rack"
      require "tana/server"
      require "tana/server/http1"
      config = Tana::Server::Config.new
      config.max_threads = THREADS
      server = Tana::Server.new(Tana::Rack::Adapter.new(RACK_APP), config)
      Tana::Server::HTTP1.enable(server)
      server.listen_unix(socket)
      server.start
      profile(ENV["TANA_BENCH_PROFILE"]) if ENV["TANA_BENCH_PROFILE"]
      sleep
    when "tana-reactor", "tana-reactor-h1"
      require "tana/server/reactor"
      require_relative "throughput_server"
      config = Tana::Server::Config.new
      server = Tana::Server::Reactor.new(ThroughputApp.new, config)
      server.listen_unix(socket)
      server.start
      profile(ENV["TANA_BENCH_PROFILE"]) if ENV["TANA_BENCH_PROFILE"]
      sleep
    when "tana-reactor-rack", "tana-reactor-h1-rack"
      require "tana/rack"
      require "tana/server/reactor"
      config = Tana::Server::Config.new
      server = Tana::Server::Reactor.new(Tana::Rack::Adapter.new(RACK_APP), config)
      server.listen_unix(socket)
      server.start
      profile(ENV["TANA_BENCH_PROFILE"]) if ENV["TANA_BENCH_PROFILE"]
      sleep
    when "puma"
      require "puma"
      require "puma/server"
      require "puma/log_writer"
      server = Puma::Server.new(RACK_APP, nil, min_threads: THREADS, max_threads: THREADS, log_writer: Puma::LogWriter.null)
      server.add_unix_listener(socket)
      server.run.join
    when "falcon"
      require "falcon"
      require "async/http/endpoint"
      require "io/endpoint/unix_endpoint"
      Sync do
        endpoint = Async::HTTP::Endpoint.parse("http://localhost", IO::Endpoint.unix(socket))
        Falcon::Server.new(Falcon::Server.middleware(RACK_APP, cache: false), endpoint).run.wait
      end
    else
      abort "unknown server #{kind}"
    end
  end
end

# One load process: `connections` threads, each with a connection.
# Writes the latencies in microseconds to out.
def load(http2, socket, path, connections, seconds, out)
  stop = now + seconds
  threads = Array.new(connections) do
    Thread.new do
      client = http2 ? Http2Client.new(socket) : Http1Client.new(socket)
      times = []
      while (started = now) < stop
        client.get(path)
        times << ((now - started) * 1_000_000).round
      end
      times
    end
  end
  out.write(threads.flat_map(&:value).pack("L*"))
end

def run(http2, socket, path, concurrency, seconds)
  processes = concurrency < 4 ? concurrency : 4
  pids = []
  readers = Array.new(processes) do
    reader, writer = IO.pipe
    pids << fork do
      reader.close
      load(http2, socket, path, concurrency / processes, seconds, writer)
      writer.close
      exit!(0)
    end
    writer.close
    reader
  end
  times = readers.flat_map { |reader| reader.read.unpack("L*") }.sort
  pids.each { |pid| Process.wait(pid) }
  times
end

kind = ARGV[0] || abort("usage: ruby -Ilib bench/throughput.rb tana|tana-rack|puma|falcon|BINARY [seconds]")
seconds = (ARGV[1] || "4").to_f
http2 = kind == "tana" || kind == "tana-rack" || kind == "tana-reactor" || kind == "tana-reactor-rack" || File.executable?(kind)
dir = Dir.mktmpdir("tana-throughput")
socket = File.join(dir, "server.sock")
pid = start_server(kind, socket)
deadline = now + 10
sleep(0.05) until File.socket?(socket) || now > deadline
abort "the server did not start" unless File.socket?(socket)

probe = http2 ? Http2Client.new(socket) : Http1Client.new(socket)

# The CPU time of a process in microseconds, from ps, for a server
# with no /gc path.
def process_cpu(pid)
  minutes, seconds = `ps -o cputime= -p #{pid}`.strip.split(":").last(2)
  ((minutes.to_i * 60) + seconds.to_f) * 1_000_000
end

gc = !File.executable?(kind)
puts "#{kind}, #{RUBY_DESCRIPTION}, #{http2 ? "HTTP/2" : "HTTP/1.1"} clients"
puts format("%-8s %12s %10s %10s %10s %10s %12s %14s", "path", "concurrency", "requests", "per second", "p50 ms", "p99 ms", "objects/req", "server us/req")
PATHS.each do |path|
  CONCURRENCY.each do |concurrency|
    before = gc ? probe.get("/gc").split.map(&:to_i) : [0, process_cpu(pid)]
    times = run(http2, socket, path, concurrency, seconds)
    after = gc ? probe.get("/gc").split.map(&:to_i) : [0, process_cpu(pid)]
    objects = (after[0] - before[0]).fdiv(times.length)
    cpu = (after[1] - before[1]).fdiv(times.length)
    puts format(
      "%-8s %12d %10d %10.0f %10.2f %10.2f %12s %14s",
      path, concurrency, times.length, times.length / seconds,
      times[times.length / 2] / 1000.0, times[(times.length * 0.99).floor] / 1000.0, gc ? objects.round(1).to_s : "-", cpu.round(1).to_s,
    )
  end
end
Process.kill("TERM", pid)
Process.wait(pid)
FileUtils.remove_entry(dir)
