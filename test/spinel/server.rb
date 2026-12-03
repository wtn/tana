# Driver for the Spinel build of the server: listens, then stops. The
# output under Spinel is compared with the output under CRuby (rake
# spinel). Serving through the compiled server is not covered here.

require "tana/server"

class Finished
  def call(response)
    puts "finished #{response.status}"
  end
end

class Hello
  def call(request, response)
    response.on_finish(Finished.new)
    response["content-type"] = "text/plain"
    response.deliver("hello " + request.path)
  end
end

server = Tana::Server.new(Hello.new)
port = server.listen_tcp("127.0.0.1", 0)
server.start
puts "listening #{port > 0}"
stats = server.stats
puts "stats #{stats["max_threads"] > 0} #{stats["requests_total"]}"
server.stop(1.0)
puts "stopped"
