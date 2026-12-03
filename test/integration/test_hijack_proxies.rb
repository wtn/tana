require "test_helper"
require "support/nginx_helper"
require "net/http"
require "rack/lint"
require "tana/rack"
require "tana/server/http1"
require "tana/server/reactor"
require "tmpdir"

class TestHijackProxies < Minitest::Test
  include NginxTest

  HAPROXY = ENV.fetch("HAPROXY", "haproxy")
  CADDY = ENV.fetch("CADDY", "caddy")

  def setup
    @dir = Dir.mktmpdir("tana-hijack")
    @log = File.join(@dir, "proxy.log")
    @handed_off = Queue.new
  end

  def teardown
    @socket&.close
    @handed_off.pop(true).close until @handed_off.empty?
    [@nginx, @proxy].compact.each do |pid|
      Process.kill("TERM", pid)
      Process.wait(pid)
    rescue Errno::ESRCH, Errno::ECHILD
      nil
    end
    @server&.stop
    FileUtils.remove_entry(@dir)
  end

  def call(env)
    io = env.fetch("rack.hijack").call
    io.timeout = 5
    if env["PATH_INFO"] == "/upgrade"
      io.write("HTTP/1.1 101 Switching Protocols\r\nConnection: Upgrade\r\nUpgrade: tana-echo\r\n\r\n")
      env.fetch("rack.response_finished") << ->(*) { @handed_off << io }
    else
      bytes = io.read(Integer(env.fetch("CONTENT_LENGTH")))
      io.write("HTTP/1.1 201 Created\r\nContent-Length: #{bytes.bytesize}\r\nConnection: close\r\n\r\n", bytes)
      io.close
    end
    [500, {}, ["ignored"]]
  end

  %i[nginx haproxy caddy].product([Tana::Server, Tana::Server::Reactor]).each do |proxy, mode|
    suffix = mode == Tana::Server ? "threaded" : "reactor"
    define_method("test_#{proxy}_#{suffix}") do
      @server = mode.new(Tana::Rack::Adapter.new(Rack::Lint.new(method(:call))))
      Tana::Server::HTTP1.enable(@server) if mode == Tana::Server
      backend = @server.listen_tcp("127.0.0.1", 0)
      @server.start
      @port = free_port
      start_proxy(proxy, backend)
      check_post
      check_upgrade
      check_post
    end
  end

  def check_post
    bytes = "first\x00\xfflast".b * 4096
    client = Net::HTTP.new("127.0.0.1", @port, nil)
    client.read_timeout = 5
    response = client.post("/", bytes, "Content-Type" => "application/octet-stream")
    assert_equal "201", response.code, -> { File.read(@log) }
    assert_equal bytes.bytesize, response.body.bytesize
    assert_equal bytes, response.body
  end

  def check_upgrade
    TCPSocket.open("127.0.0.1", @port) do |client|
      client.timeout = 5
      client.write("GET /upgrade HTTP/1.1\r\nHost: 127.0.0.1:#{@port}\r\nConnection: Upgrade\r\nUpgrade: tana-echo\r\n\r\n")
      head = client.gets("\r\n\r\n")
      assert_match(/\AHTTP\/1.1 101 /, head, -> { "#{head.inspect}\n#{File.read(@log)}" })
      assert_match(/^upgrade: tana-echo\r$/i, head)
      @socket = @handed_off.pop(timeout: 5)
      assert_kind_of IO, @socket
      client.write("ping\x00")
      assert_equal "ping\x00", @socket.read(5)
      @socket.write("pong\xff".b)
      assert_equal "pong\xff".b, client.read(5)
      @socket.close
      assert_empty client.read
    end
  end

  def start_proxy(proxy, backend)
    case proxy
    when :nginx
      return start_nginx(@port, <<~CONF)
        location / {
          proxy_http_version 1.1;
          proxy_request_buffering off;
          proxy_set_header Upgrade $http_upgrade;
          proxy_set_header Connection $http_connection;
          proxy_pass http://127.0.0.1:#{backend};
        }
      CONF
    when :haproxy
      skip "haproxy is not installed" unless system(HAPROXY, "-v", out: File::NULL, err: File::NULL)
      path = File.join(@dir, "haproxy.cfg")
      File.write(path, <<~CONF)
        global
          nbthread 1
        listen app
          mode http
          bind 127.0.0.1:#{@port}
          timeout connect 3s
          timeout client 10s
          timeout server 10s
          server tana 127.0.0.1:#{backend} proto h1
      CONF
      command = [HAPROXY, "-db", "-f", path]
    when :caddy
      skip "caddy is not installed" unless system(CADDY, "version", out: File::NULL, err: File::NULL)
      path = File.join(@dir, "Caddyfile")
      File.write(path, <<~CONF)
        {
          admin off
          auto_https off
          persist_config off
        }
        http://127.0.0.1:#{@port} {
          bind 127.0.0.1
          reverse_proxy 127.0.0.1:#{backend} {
            transport http {
              versions 1.1
            }
          }
        }
      CONF
      command = [{ "HOME" => @dir, "XDG_CONFIG_HOME" => @dir, "XDG_DATA_HOME" => @dir }, CADDY, "run", "--config", path]
    end
    @proxy = Process.spawn(*command, out: [@log, "a"], err: [:child, :out])
    wait_for_port(@port)
  end
end
