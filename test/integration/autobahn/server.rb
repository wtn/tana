# WebSocket echo server for the Autobahn Testsuite (RFC 6455 + RFC 7692).
#
#   ruby -Ilib test/integration/autobahn/server.rb threaded|reactor HOST PORT READY_FILE
#
# Uses a 20 MiB max message size so Autobahn section 9's 16 MiB payload cases
# exercise framing rather than tripping Tana's 1 MiB default.

require "tana/server"
require "tana/server/http1"
require "tana/server/reactor"
require "tana/websocket/deflate"

MAX_MESSAGE_SIZE = 20_971_520

class AutobahnEchoApp
  def call(request, response)
    unless request.websocket?
      response.status = 426
      response.deliver("websocket required\n")
      return
    end

    extension = Tana::WebSocket::Deflate.negotiate(request["sec-websocket-extensions"])
    ws = response.accept_websocket(request, nil, MAX_MESSAGE_SIZE, extension)
    while (message = ws.read)
      if ws.text?
        ws.write(message)
      else
        ws.write_binary(message)
      end
    end
  end
end

mode = ARGV[0] || abort("usage: server.rb threaded|reactor HOST PORT READY_FILE")
host = ARGV[1] || "0.0.0.0"
port = (ARGV[2] || "0").to_i
ready_file = ARGV[3] || abort("missing READY_FILE")

config = Tana::Server::Config.new
config.protocol = :h1
config.max_threads = 32
config.tunnel_idle_timeout = 30.0
config.tunnel_pong_timeout = 10.0
config.tunnel_close_timeout = 10.0
config.error_handler = lambda do |error, context|
  $stderr.puts "#{context}: #{error.class}: #{error.message}" if ENV["TANA_AUTOBAHN_ERRORS"]
end

app = AutobahnEchoApp.new
server =
  if mode == "reactor"
    Tana::Server::Reactor.new(app, config)
  else
    srv = Tana::Server.new(app, config)
    Tana::Server::HTTP1.enable(srv)
    srv
  end

bound_port = server.listen_tcp(host, port)
Signal.trap("TERM") { exit!(0) }
Signal.trap("INT") { exit!(0) }
server.start
File.write(ready_file, "#{bound_port}\n")
sleep
