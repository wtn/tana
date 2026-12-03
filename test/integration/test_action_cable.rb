require "support/rails_helper"
require "test_helper"
require "json"
require "securerandom"
require "socket"
require "tmpdir"
require "tana/websocket"
require "tana/websocket/decoder"

# Action Cable through Tana (lib/tana/action_cable.rb): a generated
# Rails app with a channel, served by `tana serve config.ru` behind
# HAProxy, with an HTTP/1.1 WebSocket client. The app runs in its own
# bundle. Skipped when rails, the gems of the generated app or haproxy
# are unavailable. TANA_TEST_RAILS selects an installed Rails version
# (TANA_TEST_RAILS=8.0.5.2) and TANA_TEST_RAILS_PATH selects a local
# Rails checkout; the default is the newest installed gem.
class TestActionCable < Minitest::Test
  include RailsTest
  include TanaTest

  ROOT = File.expand_path("../..", __dir__)
  HAPROXY = ENV.fetch("HAPROXY", "haproxy")
  # The environment without the bundle of Tana.
  UNBUNDLED = ENV.keys.grep(/\ABUNDLE|\ARUBYOPT\z|\ARUBYLIB\z/).to_h { |name| [name, nil] }.freeze
  RAILS_NEW = %w[
    --api --skip-git --skip-bundle --skip-test --skip-docker --skip-ci --skip-kamal --skip-thruster --skip-solid --skip-rubocop
    --skip-brakeman --skip-bundler-audit --skip-active-storage --skip-action-mailer --skip-action-mailbox --skip-action-text
    --skip-active-job --skip-bootsnap --skip-jbuilder --skip-system-test --skip-hotwire --skip-javascript --skip-asset-pipeline
    --database=sqlite3
  ].freeze
  RAILS_PATH = ENV["TANA_TEST_RAILS_PATH"]
  RAILS = if RAILS_PATH
    version_file = File.expand_path("RAILS_VERSION", RAILS_PATH)
    File.read(version_file).strip if File.file?(version_file)
  else
    ENV["TANA_TEST_RAILS"]
  end
  # Flags that the rails command of the version does not know are
  # left out.
  NEW_IN_8_1 = %w[--skip-bundler-audit].freeze
  KEY = "\x37\xfa\x21\x3d".b.freeze
  CHAT = { channel: "ChatChannel" }.to_json.freeze

  FILES = {
    "app/channels/application_cable/connection.rb" => <<~RUBY,
      module ApplicationCable
        class Connection < ActionCable::Connection::Base
          identified_by :visitor

          def connect
            reject_unauthorized_connection if request.params[:reject]
            self.visitor = cookies[:visitor] || "anonymous"
          end
        end
      end
    RUBY
    "app/channels/application_cable/channel.rb" => "module ApplicationCable\n  class Channel < ActionCable::Channel::Base\n  end\nend\n",
    "app/channels/chat_channel.rb" => <<~RUBY,
      class ChatChannel < ApplicationCable::Channel
        def subscribed
          stream_from "chat"
        end

        def speak(data)
          ActionCable.server.broadcast("chat", { text: data["text"], from: visitor, thread: Thread.current.name.to_s })
        end

        def flood(data)
          data["count"].times { |i| ActionCable.server.broadcast("chat", { n: i, pad: "x" * data["size"] }) }
        end
      end
    RUBY
    "config/cable.yml" => "development:\n  adapter: async\nproduction:\n  adapter: async\n",
    "config/initializers/tana.rb" => "require \"tana/action_cable\"\nTana::ActionCable.max_pending_bytes = 200_000\n",
    "config/routes.rb" => "Rails.application.routes.draw do\n  mount ActionCable.server => \"/cable\"\n  post \"/report\", to: \"reports#create\"\nend\n",
    "app/controllers/reports_controller.rb" => <<~RUBY,
      class ReportsController < ApplicationController
        def create
          File.binwrite(Rails.root.join("tmp/report.txt"), request.body.read)
          head :no_content
        end
      end
    RUBY
    # The page of the Chrome test: the JavaScript client of Action Cable
    # subscribes, performs an action, gets the broadcast and disconnects.
    "public/cable.html" => <<~HTML,
      <!doctype html>
      <meta charset="utf-8">
      <title>cable</title>
      <script src="/actioncable.js"></script>
      <script>
        document.cookie = "visitor=page";
        const log = [];
        let sent = false;
        function report() {
          if (sent) return;
          sent = true;
          fetch("/report", { method: "POST", body: log.join("|") });
        }
        const consumer = ActionCable.createConsumer("/cable");
        consumer.subscriptions.create({ channel: "ChatChannel" }, {
          connected() {
            log.push("connected " + consumer.connection.getProtocol());
            this.perform("speak", { text: "caf\u00e9 from the page" });
          },
          received(data) {
            log.push("received " + data.text + " from " + data.from);
            consumer.disconnect();
          },
          disconnected() {
            log.push("disconnected");
            report();
          },
          rejected() {
            log.push("rejected");
            report();
          },
        });
        setTimeout(() => { log.push("timeout"); report(); }, 10000);
      </script>
    HTML
  }.freeze

  # One WebSocket client of the app, over HTTP/1.1 to HAProxy.
  class Client
    attr_reader :status, :fields

    def initialize(port, path = "/cable", cookie: nil, origin: nil)
      @socket = TCPSocket.new("127.0.0.1", port)
      @decoder = Tana::WebSocket::Decoder.new(16_777_216, false)
      lines = [
        "GET #{path} HTTP/1.1", "Host: 127.0.0.1:#{port}", "Upgrade: websocket", "Connection: Upgrade",
        "Sec-WebSocket-Key: #{["tana-test-key-16"].pack("m0")}", "Sec-WebSocket-Version: 13",
        "Sec-WebSocket-Protocol: actioncable-v1-json, actioncable-unsupported", "Origin: #{origin || "http://127.0.0.1:#{port}"}",
      ]
      lines << "Cookie: #{cookie}" if cookie
      @socket.write("#{lines.join("\r\n")}\r\n\r\n")
      head = "".b
      head << @socket.readpartial(4096) until head.include?("\r\n\r\n")
      head, rest = head.split("\r\n\r\n", 2)
      @status = head.lines.first.strip
      @fields = head.lines.drop(1).to_h { |line| line.strip.split(": ", 2).then { |name, value| [name.downcase, value] } }
      @decoder.feed(rest.to_s)
    end

    def send_json(message)
      @socket.write(Tana::WebSocket.append_masked("".b, Tana::WebSocket::TEXT, message.to_json, true, KEY))
    end

    def command(command, data = nil)
      message = { command: command, identifier: CHAT }
      message[:data] = data.to_json if data
      send_json(message)
    end

    # The next message as a Hash, with the pings of Action Cable
    # skipped, or [:close, code] for a Close frame and nil at the end
    # of the connection.
    def next_message(timeout = 10)
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + timeout
      loop do
        event = @decoder.next_event
        return [:close, @decoder.close_code] if event == Tana::WebSocket::Decoder::CLOSE_FRAME

        if event == Tana::WebSocket::Decoder::TEXT_MESSAGE
          message = JSON.parse(@decoder.payload)
          return message unless message["type"] == "ping"
        elsif event == Tana::WebSocket::Decoder::NONE
          left = deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
          raise "no message within #{timeout} seconds" if left <= 0 || !@socket.wait_readable(left)

          begin
            @decoder.feed(@socket.readpartial(65_536))
          rescue EOFError
            return nil
          end
        end
      end
    end

    def close_frame(code = 1000)
      @socket.write(Tana::WebSocket.append_masked("".b, Tana::WebSocket::CLOSE, [code].pack("n"), true, KEY))
    end

    def close
      @socket.close
    end
  end

  def run_unbundled(*command, chdir:)
    output = IO.popen(UNBUNDLED, command, chdir: chdir, err: [:child, :out], &:read)
    [$?.success?, output]
  rescue SystemCallError => e
    [false, e.message]
  end

  def setup
    skip "the proxy is not installed" unless proxy_installed?

    # HAProxy takes a socket path of at most 93 bytes.
    @dir = Dir.mktmpdir("tana-ac", "/tmp")
    flags = RAILS && RAILS < "8.1" ? RAILS_NEW - NEW_IN_8_1 : RAILS_NEW
    generate_rails_app("cable", *flags, version: RAILS, path: RAILS_PATH)

    @version = File.read(File.join(@app, "Gemfile.lock"))[/^    actioncable \((.+)\)$/, 1]
    assert_equal RAILS, @version if RAILS
    puts "\n  Action Cable #{@version}" if ENV["TANA_TEST_VERBOSE"]

    FILES.each do |path, content|
      FileUtils.mkdir_p(File.dirname(File.join(@app, path)))
      File.write(File.join(@app, path), content)
    end
    prepare_app
    @socket = File.join(@dir, "tana.sock")
    @log = File.join(@dir, "tana.log")
    command = ["bundle", "exec", "ruby", "-I", File.join(ROOT, "lib"), File.join(ROOT, "exe/tana"), "serve", "config.ru", "--unix", @socket, "--health-path", "/up", *serve_options]
    @tana = Process.spawn(server_env, *command, chdir: @app, out: [@log, "a"], err: [:child, :out])
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 40
    sleep 0.05 until File.socket?(@socket) || Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
    flunk "the Rails app did not start:\n#{File.read(@log)}" unless File.socket?(@socket)

    @port = free_port
    start_proxy
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 5
    begin
      TCPSocket.new("127.0.0.1", @port).close
    rescue SystemCallError
      raise "the proxy did not start" if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline

      sleep 0.02
      retry
    end
    sleep 0.3
  end

  def prepare_app
  end

  def server_env
    UNBUNDLED.merge("RAILS_ENV" => "development")
  end

  # More options of `tana serve`.
  def serve_options
    ENV["TANA_TEST_REACTOR"] == "1" ? ["--reactor"] : []
  end

  def proxy_installed?
    system(HAPROXY, "-v", out: File::NULL, err: File::NULL)
  end

  def start_proxy
    File.write(File.join(@dir, "haproxy.cfg"), <<~CFG)
      global
        nbthread 1
      defaults
        mode http
        timeout connect 2s
        timeout client 30s
        timeout server 30s
        timeout tunnel 30s
      frontend web
        bind 127.0.0.1:#{@port}
        default_backend tana
      backend tana
        option httpchk
        http-check send meth GET uri /up
        http-check expect status 200
        server app unix@#{@socket} proto h2 check check-proto h2 inter 100ms fall 2 rise 1
    CFG
    @haproxy = Process.spawn(HAPROXY, "-db", "-f", File.join(@dir, "haproxy.cfg"), out: File::NULL, err: File::NULL)
  end

  def teardown
    [@haproxy, @tana].compact.each do |pid|
      Process.kill("TERM", pid)
      Process.wait(pid)
    rescue SystemCallError
      nil
    end
    FileUtils.remove_entry(@dir) if @dir
  end

  def logs
    extra = %w[log/development.log log/production.log].filter_map do |rel|
      full = File.join(@app, rel)
      File.read(full) if File.exist?(full)
    end
    File.read(@log) + extra.join
  end

  def test_subscribe_perform_broadcast_and_unsubscribe
    one = Client.new(@port, cookie: "visitor=ann")

    assert_equal "HTTP/1.1 101 Switching Protocols", one.status, logs.lines.last(15).join
    assert_equal "actioncable-v1-json", one.fields["sec-websocket-protocol"]
    assert_equal({ "type" => "welcome" }, one.next_message)
    one.command("subscribe")

    assert_equal({ "identifier" => CHAT, "type" => "confirm_subscription" }, one.next_message)
    two = Client.new(@port)

    assert_equal({ "type" => "welcome" }, two.next_message)
    two.command("subscribe")

    assert_equal "confirm_subscription", two.next_message["type"]
    one.command("message", { action: "speak", text: "café" })
    [one, two].each do |client|
      message = client.next_message

      assert_equal CHAT, message["identifier"]
      assert_equal ["café", "ann"], message["message"].values_at("text", "from")
    end
    # Action Cable sends no confirmation of an unsubscribe. The next
    # message of the second client is the confirmation of its second
    # subscribe, so the broadcast in between did not reach it.
    two.command("unsubscribe")
    sleep 0.3
    one.command("message", { action: "speak", text: "again" })

    assert_equal "again", one.next_message.dig("message", "text")
    one.close_frame

    assert_equal [:close, 1000], one.next_message
    two.command("subscribe")

    assert_equal "confirm_subscription", two.next_message["type"]
  ensure
    one&.close
    two&.close
  end

  # Action Cable sends a ping message every 3 seconds through transmit.
  def test_ping_of_action_cable
    one = Client.new(@port)
    one.next_message
    socket = one.instance_variable_get(:@socket)
    decoder = one.instance_variable_get(:@decoder)
    message = nil
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 8
    until message || Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
      if decoder.next_event == Tana::WebSocket::Decoder::TEXT_MESSAGE
        message = JSON.parse(decoder.payload)
      elsif socket.wait_readable(1)
        decoder.feed(socket.readpartial(65_536))
      end
    end

    assert_equal "ping", message["type"]
    assert_kind_of Integer, message["message"]
  ensure
    one&.close
  end

  def test_rejected_connection
    one = Client.new(@port, "/cable?reject=1")

    assert_equal "HTTP/1.1 101 Switching Protocols", one.status
    assert_equal({ "type" => "disconnect", "reason" => "unauthorized", "reconnect" => false }, one.next_message)
    assert_equal [:close, 1000], one.next_message
  ensure
    one&.close
  end

  # A client that subscribes and stops reading while 10 MB of
  # broadcasts go out: the other client gets each broadcast, and the
  # connection of the slow client is ended at the bound of 200000
  # bytes held.
  def test_slow_consumer
    slow = Client.new(@port)
    slow.next_message
    slow.command("subscribe")

    assert_equal "confirm_subscription", slow.next_message["type"]
    fast = Client.new(@port)
    fast.next_message
    fast.command("subscribe")

    assert_equal "confirm_subscription", fast.next_message["type"]
    fast.command("message", { action: "flood", count: 200, size: 50_000 })
    # The worker pool of Action Cable transmits broadcasts from
    # several threads, so the order on the wire is not the order of
    # the calls.
    numbers = Array.new(200) do |index|
      message = fast.next_message(20)
      assert_kind_of Hash, message, "reading client closed after #{index} broadcasts"
      message.dig("message", "n")
    end

    assert_equal (0...200).to_a, numbers.sort
    fast.command("message", { action: "speak", text: "after" })

    assert_equal "after", fast.next_message.dig("message", "text")
    # What the proxy and the sockets held reaches the slow client,
    # and then the end of its connection.
    received = 0
    last = nil
    loop do
      last = slow.next_message(20)
      break unless last.is_a?(Hash)

      received += 1
    end

    assert_operator received, :<, 200
    assert_includes [nil, [:close, 1008]], last
    assert_equal 1, logs.scan("WebSocket error occurred: WEBSOCKET-SLOW-CONSUMER").size
  ensure
    slow&.close
    fast&.close
  end

  CHROME = ENV.fetch("CHROME", "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome")

  # The JavaScript client of the actioncable gem in headless Chrome,
  # through HAProxy.
  def test_javascript_client_in_chrome
    skip "Chrome is not installed" unless File.executable?(CHROME)

    ok, path = run_unbundled("bundle", "info", "actioncable", "--path", chdir: @app)
    skip "the actioncable gem was not found: #{path}" unless ok

    FileUtils.cp(File.join(path.strip, "app/assets/javascripts/actioncable.js"), File.join(@app, "public/actioncable.js"))
    report = File.join(@app, "tmp/report.txt")
    chrome = Process.spawn(
      CHROME, "--headless=new", "--disable-gpu", "--no-first-run", "--disable-background-networking",
      "--user-data-dir=#{File.join(@dir, "chrome-profile")}", "http://127.0.0.1:#{@port}/cable.html",
      out: File::NULL, err: File::NULL, pgroup: true,
    )
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 25
    sleep 0.1 until File.size?(report) || Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline

    assert_path_exists report, logs.lines.last(15).join
    assert_equal "connected actioncable-v1-json|received café from the page from page|disconnected", File.read(report, encoding: "UTF-8"), logs.lines.last(15).join
  ensure
    if chrome
      begin
        Process.kill("KILL", -chrome)
      rescue Errno::ESRCH, Errno::EPERM
        nil
      end
      Process.wait(chrome)
    end
  end

  # Action Cable's check of the Origin field stays in charge.
  def test_origin_that_is_not_allowed
    one = Client.new(@port, origin: "http://evil.example")

    assert_equal "HTTP/1.1 404 Not Found", one.status
  ensure
    one&.close
  end
end

# Action Cable behind nginx: the path /cable goes to Tana over
# HTTP/1.1 (examples/nginx.conf, tana serve --h1-websocket), and
# the other requests over HTTP/2, on one socket.
class TestActionCableNginx < TestActionCable
  NGINX = ENV.fetch("NGINX", "nginx")

  def self.runnable_methods
    super.grep(/subscribe_perform|javascript_client|slow_consumer|rejected_connection|origin/)
  end

  def serve_options
    ENV["TANA_TEST_REACTOR"] == "1" ? ["--reactor"] : ["--h1-websocket"]
  end

  def proxy_installed?
    system(NGINX, "-v", out: File::NULL, err: File::NULL)
  end

  def start_proxy
    paths = %w[client_body proxy fastcgi uwsgi scgi].map { |name| "  #{name}_temp_path #{name};\n" }.join
    config = File.read(File.join(ROOT, "examples/nginx.conf"))
    {
      "worker_processes auto;\n" => "daemon off;\nworker_processes 1;\npid nginx.pid;\nerror_log stderr crit;\n",
      "http {\n" => "http {\n  access_log off;\n#{paths}",
      "server unix:/run/tana/tana.sock;" => "server unix:#{@socket};",
      "listen 127.0.0.1:8080;" => "listen 127.0.0.1:#{@port};",
    }.each do |from, to|
      raise "examples/nginx.conf has no #{from.inspect}" unless config.include?(from)

      config = config.gsub(from) { to }
    end
    File.write(File.join(@dir, "nginx.conf"), config)
    @haproxy = Process.spawn(NGINX, "-p", @dir, "-c", "nginx.conf", out: File::NULL, err: File::NULL)
  end
end

# Action Cable with eager loading enabled (RAILS_ENV=production),
# where classes load during boot rather than on the first request.
class TestActionCableProduction < TestActionCable
  def self.runnable_methods
    super.grep(/subscribe_perform/)
  end

  def prepare_app
    File.open(File.join(@app, "config/environments/production.rb"), "a") do |file|
      file.puts "Rails.application.configure { config.assume_ssl = false; config.force_ssl = false }"
    end
  end

  def server_env
    UNBUNDLED.merge("RAILS_ENV" => "production", "SECRET_KEY_BASE" => SecureRandom.hex(64))
  end
end
