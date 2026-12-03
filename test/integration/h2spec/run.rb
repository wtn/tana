# Runs h2spec against a Tana::Server on a TCP port.
#
#   ruby -Ilib test/integration/h2spec/run.rb [h2spec arguments]
#
# The app reads the request body and answers 200 with a short body, as
# h2spec expects of a server. Exits with the status of h2spec.

require "tana/server"

class H2specApp
  def call(request, response)
    size = request.body.read_all.bytesize
    response["content-type"] = "text/plain"
    response.deliver("path #{request.path}, #{size} request bytes\n")
  end
end

config = Tana::Server::Config.new
config.error_handler = ->(error, context) { $stderr.puts "#{context}: #{error.message}" if ENV["TANA_H2SPEC_ERRORS"] }
server = Tana::Server.new(H2specApp.new, config)
port = server.listen_tcp("127.0.0.1", 0)
server.start
status = system("h2spec", "-h", "127.0.0.1", "-p", port.to_s, *ARGV)
server.stop(1.0)
exit(status ? 0 : 1)
