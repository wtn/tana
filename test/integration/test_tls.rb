require "test_helper"
require "support/tls_helper"
require "support/nginx_helper"
require "net/http"
require "socket"
require "tmpdir"
require "tana/websocket"
require "tana/websocket/decoder"

# TLS connections to Tana from curl, HAProxy, nginx and Caddy.
class TestTLS < Minitest::Test
  include TanaTest
  include TLSTest
  include NginxTest

  ROOT = File.expand_path("../..", __dir__)
  HAPROXY = ENV.fetch("HAPROXY", "haproxy")
  CADDY = ENV.fetch("CADDY") { File.executable?("/opt/homebrew/opt/caddy/bin/caddy") ? "/opt/homebrew/opt/caddy/bin/caddy" : "caddy" }
  KEY = "\x37\xfa\x21\x3d".b.freeze

  APP = <<~RUBY.freeze
    require "tana/websocket"
    class Hello
      def call(request, response)
        if request.websocket?
          socket = response.accept_websocket(request)
          while (message = socket.read)
            socket.write("echo \#{message}")
          end
        elsif request.path == "/upstream"
          response.deliver("\#{request.hop_scheme} \#{request.http_version}")
        elsif request.path == "/big"
          response.deliver("x" * 300_000)
        else
          response.deliver("scheme=\#{request.hop_scheme} :scheme=\#{request.scheme} path=\#{request.path}")
        end
      end
    end
    Tana.app = Hello.new
    Tana.config.goaway_delay = 0.0
  RUBY

  def setup
    @dir = Dir.mktmpdir("tana-tls")
    File.write(File.join(@dir, "app.rb"), APP)
    File.write(File.join(@dir, "chain.pem"), certificates[:chain])
    File.write(File.join(@dir, "key.pem"), certificates[:key])
    @ca = File.join(@dir, "ca.pem")
    File.write(@ca, certificates[:ca].to_pem)
    @tls_port = free_port
    @log = File.join(@dir, "tana.log")
  end

  def start_tana(*flags)
    command = [RbConfig.ruby, "-I", File.join(ROOT, "lib"), File.join(ROOT, "exe/tana"), "serve", File.join(@dir, "app.rb"),
               "--port", @tls_port.to_s, *flags, "--tls-cert", File.join(@dir, "chain.pem"), "--tls-key", File.join(@dir, "key.pem"), "--health-path", "/up"]
    @tana = Process.spawn(*command, out: [@log, "a"], err: [:child, :out])
    wait_for_port(@tls_port)
  end

  def teardown
    [@nginx, @caddy, @haproxy, @tana].compact.each do |pid|
      Process.kill("TERM", pid)
      Process.wait(pid)
    rescue SystemCallError
      nil
    end
    FileUtils.remove_entry(@dir) if @dir
  end

  def curl(*arguments)
    IO.popen(["curl", "-sS", "--max-time", "10", *arguments], err: [:child, :out], &:read)
  end

  # server_options is what follows the address on the server line.
  def start_haproxy(server_options)
    skip "haproxy is not installed" unless system(HAPROXY, "-v", out: File::NULL, err: File::NULL)

    @port = free_port
    File.write(File.join(@dir, "haproxy.cfg"), <<~CFG)
      global
        nbthread 1
      defaults
        mode http
        timeout connect 2s
        timeout client 10s
        timeout server 10s
        timeout tunnel 30s
      frontend web
        bind 127.0.0.1:#{@port}
        default_backend tana
      backend tana
        http-reuse always
        option httpchk
        http-check send meth GET uri /up
        http-check expect status 200
        server app 127.0.0.1:#{@tls_port} #{server_options} inter 100ms fall 2 rise 1
    CFG
    @haproxy = Process.spawn(HAPROXY, "-db", "-f", File.join(@dir, "haproxy.cfg"), out: File::NULL, err: File::NULL)
    wait_for_port(@port)
    sleep 0.4
  end

  def test_curl_speaks_http2_over_tls
    start_tana("--h2")
    skip "curl is not installed" unless system("curl", "--version", out: File::NULL, err: File::NULL)

    out = curl("--http2", "--cacert", @ca, "-w", "\n%{http_version} %{http_code}", "https://localhost:#{@tls_port}/a?b=1")

    assert_equal "scheme=https :scheme=https path=/a\n2 200", out, File.read(@log)
    assert_equal 300_000, curl("--http2", "--cacert", @ca, "https://localhost:#{@tls_port}/big").bytesize
  end

  # curl with no trust in the test CA refuses the certificate.
  def test_curl_verifies_the_certificate
    start_tana("--h2")
    skip "curl is not installed" unless system("curl", "--version", out: File::NULL, err: File::NULL)

    out = curl("--http2", "-w", "%{http_code}", "https://localhost:#{@tls_port}/a")

    refute_includes out, "scheme=https"
  end

  # An HTTP/1.1 client gets the 426 that says the server speaks
  # HTTP/2, as on a cleartext listener.
  def test_curl_with_http1_alone_gets_a_426
    start_tana
    skip "curl is not installed" unless system("curl", "--version", out: File::NULL, err: File::NULL)

    out = curl("--http1.1", "--cacert", @ca, "-w", "\n%{http_code}", "https://localhost:#{@tls_port}/a")

    assert_includes out, "This server (Tana) speaks HTTP/2, and the request came as HTTP/1.x."
    assert out.end_with?("\n426"), out
  end

  def test_h1_tls_selects_http1_from_a_dual_offer
    start_tana("--h1")
    assert_equal "1.1 200", curl_protocol("--http2")
  end

  def test_h2_tls_rejects_an_http1_only_offer
    start_tana("--h2", "--reactor")
    assert_equal "2 200", curl_protocol("--http2")
    assert_equal "0 000", curl_protocol("--http1.1").lines.last
  end

  def test_dual_tls
    start_tana("--h1", "--h2", "--workers", "2")
    assert_equal "2 200", curl_protocol("--http2")
    assert_equal "1.1 200", curl_protocol("--http1.1")
  end

  def curl_protocol(flag)
    skip "curl is not installed" unless system("curl", "--version", out: File::NULL, err: File::NULL)

    curl(flag, "--cacert", @ca, "-o", File::NULL, "-w", "%{http_version} %{http_code}", "https://localhost:#{@tls_port}/a")
  end

  def haproxy_requests
    assert_equal "scheme=https :scheme=https path=/a\n200", curl("-w", "\n%{http_code}", "http://127.0.0.1:#{@port}/a")
    assert_equal 300_000, curl("http://127.0.0.1:#{@port}/big").bytesize
    statuses = Array.new(20) { curl("-o", File::NULL, "-w", "%{http_code}", "http://127.0.0.1:#{@port}/n") }

    assert_equal ["200"], statuses.uniq
  end

  # HAProxy verifies the certificate of Tana and offers ALPN h2.
  def test_haproxy_backend_with_alpn
    start_tana("--h2")
    start_haproxy("ssl verify required ca-file #{@ca} sni str(localhost) alpn h2 check check-ssl check-sni localhost check-alpn h2")
    haproxy_requests
  end

  # HAProxy with `proto h2` sends no ALPN extension.
  def test_haproxy_backend_with_proto_h2_and_no_alpn
    start_tana("--h2")
    start_haproxy("ssl verify required ca-file #{@ca} sni str(localhost) proto h2 check check-ssl check-sni localhost check-proto h2")
    haproxy_requests
  end

  def test_websocket_through_haproxy_over_tls
    start_tana("--h2")
    start_haproxy("ssl verify required ca-file #{@ca} sni str(localhost) alpn h2 check check-ssl check-sni localhost check-alpn h2")
    socket = TCPSocket.new("127.0.0.1", @port)
    socket.write("GET /ws HTTP/1.1\r\nHost: 127.0.0.1:#{@port}\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n" \
                 "Sec-WebSocket-Key: #{["tana-test-key-16"].pack("m0")}\r\nSec-WebSocket-Version: 13\r\n\r\n")
    head = "".b
    head << socket.readpartial(4096) until head.include?("\r\n\r\n")

    assert_equal "HTTP/1.1 101 Switching Protocols", head.lines.first.strip
    decoder = Tana::WebSocket::Decoder.new(1_048_576, false)
    decoder.feed(head.split("\r\n\r\n", 2)[1].to_s)
    message = "m" * 100_000
    socket.write(Tana::WebSocket.append_masked("".b, Tana::WebSocket::TEXT, message, true, KEY))
    decoder.feed(socket.readpartial(65_536)) while decoder.next_event != Tana::WebSocket::Decoder::TEXT_MESSAGE

    assert_equal "echo #{message}", decoder.payload
  ensure
    socket&.close
  end

  def wrong_ca
    path = File.join(@dir, "other-ca.pem")
    key = OpenSSL::PKey::EC.generate("prime256v1")
    File.write(path, TLSTest.certificate("/CN=Other CA", key, nil, nil, true).to_pem)
    path
  end

  def check_upstream(version)
    http = Net::HTTP.new("127.0.0.1", @port, nil)
    http.read_timeout = 5
    response = http.get("/upstream")
    assert_equal "200", response.code, File.read(@log)
    assert_equal "https HTTP/#{version}", response.body
    assert_equal "x" * 300_000, http.get("/big").body
  end

  def check_untrusted_upstream
    http = Net::HTTP.new("127.0.0.1", @port, nil)
    http.read_timeout = 5
    assert_equal "502", http.get("/upstream").code, File.read(@log)
    assert_match(/certificate verify error|certificate signed by unknown authority/i, File.read(@log))
  end

  def nginx_upstream(version, ca = @ca)
    start_tana("--h1", "--h2")
    @port = free_port
    start_nginx(@port, <<~CONF)
      proxy_http_version #{version};
      proxy_ssl_verify on;
      proxy_ssl_server_name on;
      proxy_ssl_name localhost;
      location / {
        proxy_ssl_trusted_certificate #{ca};
        proxy_pass https://127.0.0.1:#{@tls_port};
      }
    CONF
  end

  def test_nginx_tls_http1
    nginx_upstream("1.1")
    check_upstream("1.1")
  end

  def test_nginx_tls_http2
    nginx_upstream("2")
    check_upstream("2")
  end

  def test_nginx_rejects_untrusted_upstream
    nginx_upstream("1.1", wrong_ca)
    check_untrusted_upstream
  end

  def caddy_upstream(versions, ca = @ca)
    skip "caddy is not installed" unless system(CADDY, "version", out: File::NULL, err: File::NULL)

    start_tana("--h1", "--h2")
    @port = free_port
    config = File.join(@dir, "Caddyfile")
    File.write(config, <<~CONF)
      {
        admin off
        auto_https off
        persist_config off
      }
      http://127.0.0.1:#{@port} {
        reverse_proxy https://127.0.0.1:#{@tls_port} {
          transport http {
            tls_trust_pool file #{ca}
            tls_server_name localhost
            versions #{versions}
          }
        }
      }
    CONF
    env = { "HOME" => @dir, "XDG_DATA_HOME" => @dir, "XDG_CONFIG_HOME" => @dir }
    @caddy = Process.spawn(env, CADDY, "run", "--config", config, "--adapter", "caddyfile", out: [@log, "a"], err: [:child, :out])
    wait_for_port(@port)
  end

  def test_caddy_tls_http1
    caddy_upstream("1.1")
    check_upstream("1.1")
  end

  def test_caddy_tls_http2
    caddy_upstream("1.1 2")
    check_upstream("2")
  end

  def test_caddy_rejects_untrusted_upstream
    caddy_upstream("1.1 2", wrong_ca)
    check_untrusted_upstream
  end

  def test_tls13_peer_key_update
    begin
      help = IO.popen(["openssl", "s_client", "-help"], err: [:child, :out], &:read)
    rescue Errno::ENOENT
      skip "openssl unavailable"
    end
    skip "openssl s_client lacks advanced commands" unless help.include?("-adv ")

    start_tana("--h1")
    trace = File.join(@dir, "messages")
    command = [
      "openssl", "s_client", "-connect", "127.0.0.1:#{@tls_port}", "-tls1_3",
      "-CAfile", @ca, "-verify_return_error", "-alpn", "http/1.1",
      "-adv", "-brief", "-msg", "-msgfile", trace,
    ]
    IO.popen(command, "r+", err: [:child, :out]) do |client|
      client.timeout = 5.0
      client.write("{keyup:req}GET /updated HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n")
      output = client.read
      assert_includes output, "200 OK"
      assert_includes output, "path=/updated"
    end
    assert_predicate $?, :success?
    messages = File.read(trace)
    assert_match(/^>>> .*KeyUpdate/, messages)
    assert_match(/^<<< .*KeyUpdate/, messages)
  end
end
