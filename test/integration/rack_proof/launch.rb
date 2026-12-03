# Starts Tana with a Rack config file behind a proxy, for rack-proof,
# which speaks HTTP/1.1 to one TCP port:
#
#   ruby -Ilib test/integration/rack_proof/launch.rb haproxy|nginx PORT config.ru
#
# Tana listens on a UNIX socket in a temporary directory, and the proxy
# listens on 127.0.0.1:PORT and forwards over cleartext HTTP/2. Runs
# until SIGTERM or SIGINT, then stops the proxy and the server.

require "fileutils"
require "socket"
require "tmpdir"
require "tana/server"
require "tana/cli/rackup"

proxy, port, rackup = ARGV
abort "usage: launch.rb haproxy|nginx PORT config.ru" unless %w[haproxy nginx].include?(proxy) && port && rackup

# HAProxy takes a socket path of at most 93 bytes, so the directory is
# under /tmp and not under a long TMPDIR.
dir = Dir.mktmpdir("tana-rp", "/tmp")
socket = File.join(dir, "tana.sock")
app = Tana::CLI::Rackup.app(rackup, false) or exit(1)
config = Tana::Server::Config.new
config.goaway_delay = 0.0
config.drain_timeout = 1.0
server = Tana::Server.new(app, config)
server.listen_unix(socket)
server.start

if proxy == "haproxy"
  File.write(File.join(dir, "haproxy.cfg"), <<~CFG)
    global
      nbthread 1
    defaults
      mode http
      timeout connect 2s
      timeout client 30s
      timeout server 30s
      timeout tunnel 30s
    frontend web
      bind 127.0.0.1:#{port}
      default_backend tana
    backend tana
      server app unix@#{socket} proto h2
  CFG
  command = [ENV.fetch("HAPROXY", "haproxy"), "-db", "-f", File.join(dir, "haproxy.cfg")]
else
  File.write(File.join(dir, "nginx.conf"), <<~CONF)
    daemon off;
    worker_processes 1;
    pid nginx.pid;
    error_log stderr crit;
    events { worker_connections 256; }
    http {
      access_log off;
      client_body_temp_path client_body;
      proxy_temp_path proxy;
      fastcgi_temp_path fastcgi;
      uwsgi_temp_path uwsgi;
      scgi_temp_path scgi;
      upstream tana {
        server unix:#{socket};
        keepalive 8;
      }
      server {
        listen 127.0.0.1:#{port};
        location / {
          proxy_pass http://tana;
          proxy_http_version 2;
          proxy_set_header Host $http_host;
          proxy_buffering off;
          proxy_request_buffering off;
        }
      }
    }
  CONF
  command = [ENV.fetch("NGINX", "nginx"), "-p", dir, "-c", "nginx.conf"]
end
pid = Process.spawn(*command)

stop = Queue.new
%w[TERM INT].each { |name| Signal.trap(name) { stop << name } }
Thread.new do
  Process.wait(pid)
  stop << "proxy exit"
end
stop.pop
begin
  Process.kill("TERM", pid)
rescue Errno::ESRCH
  nil
end
server.stop(1.0)
FileUtils.remove_entry(dir)
