# Driver for the Spinel build of a server with two TCP listeners
# (127.0.0.1 and ::1) and a UNIX socket listener: listens on the
# three, serves one request over IPv6, then stops. The output under
# Spinel is compared with the output under CRuby (rake spinel).

require "tana/client"
require "tana/server"

# Values from the app thread, which the main thread prints in a fixed order.
FINISHED = Queue.new

class Finished
  def call(response)
    FINISHED << response.status
  end
end

class Hello
  def call(request, response)
    response.on_finish(Finished.new)
    response["content-type"] = "text/plain"
    address = request.remote_address
    response.deliver("hello " + request.path + " from " + (address.nil? ? "-" : address))
  end
end

path = "/tmp/tana-spinel-driver-" + Process.pid.to_s + ".sock"
server = Tana::Server.new(Hello.new)
port = server.listen_tcp("127.0.0.1", 0)
port6 = server.listen_tcp("::1", 0)
server.listen_unix(path)
server.start
puts "listening #{port > 0} #{port6 > 0} #{File.socket?(path)}"
client = Tana::Client.tcp("::1", port6)
client.start
response = client.request("GET", "/v6")
puts "status #{response.status} body #{response.body}"
puts "finished #{FINISHED.pop}"
client.close
server.stop(1.0)
puts "stopped #{!File.exist?(path)}"
