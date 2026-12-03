# Memory of idle Action Cable connections on Tana: generates a Rails
# app, serves it with `tana serve` behind HAProxy, opens WebSocket
# clients that subscribe and then only answer nothing, and prints the
# RSS and the thread count of the Tana process.
#
#   ruby bench/cable_memory.rb [COUNT ...]     # default: 0 250 1000
#
# HTTP_REUSE sets http-reuse of the HAProxy backend (default safe).
require "fileutils"
require "json"
require "socket"
require "tmpdir"

ROOT = File.expand_path("..", __dir__)
$LOAD_PATH.unshift(File.join(ROOT, "lib"))
require "tana/websocket"

COUNTS = ARGV.empty? ? [0, 250, 1000] : ARGV.map(&:to_i)
UNBUNDLED = ENV.keys.grep(/\ABUNDLE|\ARUBYOPT\z|\ARUBYLIB\z/).to_h { |name| [name, nil] }
RAILS_NEW = %w[
  --api --skip-git --skip-bundle --skip-test --skip-docker --skip-ci --skip-kamal --skip-thruster --skip-solid --skip-rubocop
  --skip-brakeman --skip-bundler-audit --skip-active-storage --skip-action-mailer --skip-action-mailbox --skip-action-text
  --skip-active-job --skip-bootsnap --skip-jbuilder --skip-system-test --skip-hotwire --skip-javascript --skip-asset-pipeline
  --database=sqlite3
].freeze
KEY = "\x37\xfa\x21\x3d".b.freeze
FILES = {
  "app/channels/application_cable/connection.rb" => "module ApplicationCable\n  class Connection < ActionCable::Connection::Base\n  end\nend\n",
  "app/channels/application_cable/channel.rb" => "module ApplicationCable\n  class Channel < ActionCable::Channel::Base\n  end\nend\n",
  "app/channels/chat_channel.rb" => "class ChatChannel < ApplicationCable::Channel\n  def subscribed\n    stream_from \"chat\"\n  end\nend\n",
  "config/initializers/tana.rb" => "require \"tana/action_cable\"\nTana.config.max_tunnels = #{COUNTS.max + 16}\nActionCable.server.config.disable_request_forgery_protection = true\n",
  "config/cable.yml" => "production:\n  adapter: async\n",
  "config/routes.rb" => "Rails.application.routes.draw do\n  mount ActionCable.server => \"/cable\"\nend\n",
}.freeze

def run(*command, chdir:)
  output = IO.popen(UNBUNDLED, command, chdir: chdir, err: [:child, :out], &:read)
  abort "#{command.first(2).join(" ")} failed:\n#{output}" unless $?.success?
end

def open_client(port)
  socket = TCPSocket.new("127.0.0.1", port)
  socket.write("GET /cable HTTP/1.1\r\nHost: 127.0.0.1:#{port}\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n" \
               "Sec-WebSocket-Key: #{["tana-test-key-16"].pack("m0")}\r\nSec-WebSocket-Version: 13\r\n" \
               "Sec-WebSocket-Protocol: actioncable-v1-json\r\nOrigin: http://127.0.0.1:#{port}\r\n\r\n")
  head = "".b
  head << socket.readpartial(4096) until head.include?("\r\n\r\n")
  abort "no upgrade: #{head.lines.first}" unless head.start_with?("HTTP/1.1 101")

  message = { command: "subscribe", identifier: { channel: "ChatChannel" }.to_json }.to_json
  socket.write(Tana::WebSocket.append_masked("".b, Tana::WebSocket::TEXT, message, true, KEY))
  socket
end

def measure(pid)
  rss = `ps -o rss= -p #{pid}`.to_i
  threads = `ps -M -p #{pid}`.lines.length - 1
  [rss, threads]
end

dir = Dir.mktmpdir("tana-cm", "/tmp")
pids = []
begin
  run("rails", "new", "cable", *RAILS_NEW, chdir: dir)
  app = File.join(dir, "cable")
  run("bundle", "install", "--local", chdir: app)
  FILES.each do |path, content|
    FileUtils.mkdir_p(File.dirname(File.join(app, path)))
    File.write(File.join(app, path), content)
  end
  unix = File.join(dir, "tana.sock")
  command = ["bundle", "exec", "ruby", "-I", File.join(ROOT, "lib"), File.join(ROOT, "exe/tana"), "serve", "config.ru", "--unix", unix, "--health-path", "/up"]
  # --timeslice 0: no second start, so the pid is the server.
  tana = Process.spawn(UNBUNDLED.merge("RAILS_ENV" => "production", "SECRET_KEY_BASE" => "x" * 64), *command, "--timeslice", "0",
                       chdir: app, out: File.join(dir, "tana.log"), err: [:child, :out])
  pids << tana
  60.times { File.socket?(unix) ? break : sleep(0.5) }
  abort "the app did not start:\n#{File.read(File.join(dir, "tana.log"))}" unless File.socket?(unix)

  server = TCPServer.new("127.0.0.1", 0)
  port = server.local_address.ip_port
  server.close
  File.write(File.join(dir, "haproxy.cfg"), <<~CFG)
    global
      nbthread 1
      maxconn 20000
    defaults
      mode http
      timeout connect 2s
      timeout client 300s
      timeout server 300s
      timeout tunnel 300s
    frontend web
      bind 127.0.0.1:#{port}
      default_backend tana
    backend tana
      http-reuse #{ENV.fetch("HTTP_REUSE", "safe")}
      server app unix@#{unix} proto h2
  CFG
  pids << Process.spawn("haproxy", "-db", "-f", File.join(dir, "haproxy.cfg"), out: File::NULL, err: File::NULL)
  sleep 1

  # One connection opened and closed, so that Action Cable is loaded.
  open_client(port).close
  sleep 2
  clients = []
  rows = COUNTS.sort.map do |count|
    clients << open_client(port) while clients.length < count
    # Three pings of Action Cable pass before the measurement.
    sleep 10
    clients.each { |socket| socket.read_nonblock(1_000_000, exception: false) }
    rss, threads = measure(tana)
    puts format("%5d connections: RSS %7d KB, %5d threads", count, rss, threads)
    [count, rss]
  end
  first = rows.first
  rows.drop(1).each do |count, rss|
    puts format("%5d connections: %.1f KB per connection above %d", count, (rss - first[1]).to_f / (count - first[0]), first[0])
  end
  log = File.read(File.join(dir, "tana.log"))
  puts log.lines.grep(/error|Error/).first(5).join
ensure
  pids.reverse_each do |pid|
    Process.kill("TERM", pid)
    Process.wait(pid)
  rescue SystemCallError
    nil
  end
  FileUtils.remove_entry(dir)
end
