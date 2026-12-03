# The Tana app of bench/throughput.rb. Run as a program, it serves the
# app on the UNIX socket named by the first argument, which is how the
# Spinel build is measured:
#
#   spinel -I lib bench/throughput_server.rb -o tmp/throughput_server
#   ruby -Ilib bench/throughput.rb tmp/throughput_server

require "tana/server"

class ThroughputApp
  BODY_2K = ("x" * 2048).freeze
  BODY_100K = ("x" * 102_400).freeze

  def call(request, response)
    path = request.path
    response["content-type"] = "text/plain"
    if path == "/2k"
      response.deliver(BODY_2K)
    elsif path == "/100k"
      response.deliver(BODY_100K)
    elsif path == "/sleep"
      sleep(0.005)
      response.deliver("ok")
    elsif path == "/gc"
      response.deliver("#{GC.stat(:total_allocated_objects)} #{Process.clock_gettime(Process::CLOCK_PROCESS_CPUTIME_ID, :microsecond)}")
    else
      response.deliver("ok")
    end
  end
end

if $PROGRAM_NAME == __FILE__
  config = Tana::Server::Config.new
  config.max_threads = 16
  server = Tana::Server.new(ThroughputApp.new, config)
  server.listen_unix(ARGV[0])
  server.start
  sleep
end
