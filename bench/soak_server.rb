#   spinel -I lib bench/soak_server.rb -o tmp/soak_server
#   SPINEL_WORKERS=1 ruby bench/soak.rb --workers 1 --binary tmp/soak_server
require "tana/server"
require "tana/server/tls"
require "tana/server/http1"
require_relative "soak_app"

config = Tana::Server::Config.new
SoakApp.configure(config)
config.protocol = :both
config.metrics_path = "/metrics"
server = Tana::Server.new(SoakApp.new, config)
Tana::Server::HTTP1.enable(server)
context = Tana::Server::TLS.context(File.read(ARGV[1]), File.read(ARGV[2]))
Tana::Server::TLS.listen(server, "127.0.0.1", ARGV[0].to_i, context)
server.start
sleep
