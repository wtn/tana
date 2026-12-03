# CRuby allocations for the /small app from bench/throughput.rb.
#   ruby -Ilib bench/allocations.rb threaded
#   ruby -Ilib bench/allocations.rb reactor

require "json"
require "objspace"
require "socket"
require "tana/server/http1"
require "tana/server/reactor"
require_relative "throughput_server"

REQUEST = "GET /small HTTP/1.1\r\nHost: localhost\r\n\r\n".freeze
COUNT = 500

# Keep the client's allocations out of the server's heap.
def run_client(port, control)
  TCPSocket.open("127.0.0.1", port) do |socket|
    socket.timeout = 10
    2.times do
      COUNT.times do
        socket.write(REQUEST)
        head = socket.gets("\r\n\r\n")
        raise "unexpected response" unless head&.start_with?("HTTP/1.1 200 ") && socket.read(2) == "ok"
      end
      control.write("x")
      break unless control.read(1)
    end
  end
end

def profile(control)
  raise "warmup failed" unless control.read(1)

  GC.start
  GC.disable
  generation = GC.count
  total = ObjectSpace.trace_object_allocations do
    before = GC.stat(:total_allocated_objects)
    control.write("x")
    raise "client failed" unless control.read(1)

    GC.stat(:total_allocated_objects) - before
  end
  [total, ObjectSpace.dump_all(output: :string, since: generation)]
ensure
  GC.enable
end

def report(total, dump)
  sites = Hash.new(0)
  dump.each_line do |line|
    row = JSON.parse(line)
    next unless row["file"]

    file = row["file"].delete_prefix("#{Dir.pwd}/")
    sites[[file, row["line"], row["type"]]] += 1
  end
  puts format("%.2f objects/request over %d requests", total.to_f / COUNT, COUNT)
  puts "objects/req  type     allocation site (>= 0.1 objects/request)"
  sites.sort_by { |_, count| -count }.each do |(file, line, type), count|
    next if count < COUNT / 10

    puts format("%11.2f  %-8s %s:%d", count.to_f / COUNT, type, file, line)
  end
end

mode = ARGV.first
abort "expected threaded or reactor" unless %w[threaded reactor].include?(mode)
server = (mode == "threaded" ? Tana::Server : Tana::Server::Reactor).new(ThroughputApp.new)
Tana::Server::HTTP1.enable(server) if mode == "threaded"
port = server.listen_tcp("127.0.0.1", 0)
control, peer = UNIXSocket.pair
pid = fork do
  control.close
  run_client(port, peer)
  exit! 0
end
peer.close
begin
  server.start
  control.timeout = 20
  report(*profile(control))
ensure
  control.close
  server.stop
  Process.wait(pid)
end
