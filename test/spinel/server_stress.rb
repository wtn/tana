# Concurrency stress driver for Spinel (no GVL) and CRuby:
# - Multiple concurrent client threads sharing the server pool
# - Multiplexed small requests, streaming request bodies, and large
#   responses that trigger the lazy writer thread and WINDOW_UPDATE
# - Deterministic output so test/spinel/report.rb compares CRuby and Spinel.

require "socket"
require "tana/client"
require "tana/server"

class StressApp
  BIG = ("a" * 131_072).freeze

  def call(request, response)
    path = request.path
    if path == "/big"
      response["content-type"] = "application/octet-stream"
      response.deliver(BIG)
    elsif path == "/echo"
      body = request.body.read_all
      response["content-type"] = "text/plain"
      response.deliver("#{body.bytesize}:#{body.getbyte(0)}:#{body.getbyte(-1)}")
    else
      response["content-type"] = "text/plain"
      response.deliver("ok:" + path)
    end
  end
end

config = Tana::Server::Config.new
config.max_threads = 8
server = Tana::Server.new(StressApp.new, config)
port = server.listen_tcp("127.0.0.1", 0)
server.start

# 1. Six concurrent clients each send 25 small requests + 5 echo requests.
workers = 6.times.map do |id|
  Thread.new do
    c = Tana::Client.tcp("127.0.0.1", port, timeout: 10.0)
    c.start
    ok = true
    25.times do |i|
      res = c.request("GET", "/c#{id}/#{i}")
      ok = false unless res.status == 200 && res.body == "ok:/c#{id}/#{i}"
    end
    5.times do |i|
      payload = ("A".ord + id).chr + ("x" * (1024 * (i + 1))) + ("0".ord + i).chr
      res = c.request("POST", "/echo", [["content-length", payload.bytesize.to_s]], payload)
      want = "#{payload.bytesize}:#{payload.getbyte(0)}:#{payload.getbyte(-1)}"
      ok = false unless res.status == 200 && res.body == want
    end
    c.close
    ok
  end
end

small_ok = workers.map(&:value)
puts "small #{small_ok.all?}"

# 2. Four concurrent clients with default 64 KiB flow-control windows fetch
#    128 KiB responses, exercising WINDOW_UPDATE backpressure and the lazy writer.
big_workers = 4.times.map do
  Thread.new do
    c = Tana::Client.tcp("127.0.0.1", port, timeout: 10.0)
    c.start
    ok = true
    4.times do
      res = c.request("GET", "/big")
      ok = false unless res.status == 200 && res.body.bytesize == 131_072 && res.body == StressApp::BIG
    end
    c.close
    ok
  end
end

big_ok = big_workers.map(&:value)
puts "big #{big_ok.all?}"
puts "writers_started #{server.counters.event("writer.started") > 0}"
puts "requests #{server.counters.requests_total}"

server.stop(2.0)
puts "stopped"
