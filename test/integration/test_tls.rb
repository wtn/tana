require "test_helper"
require "support/tls_helper"
require "socket"
require "tmpdir"
require "tana/websocket"
require "tana/websocket/decoder"

# `tana serve` with a TLS listener: curl speaking HTTP/2 over TLS to
# Tana, and HAProxy with a TLS connection to Tana as its backend, with
# ALPN and with `proto h2` alone. Skipped when curl or haproxy is not
# installed.
class TestTLS < Minitest::Test
  include TanaTest
  include TLSTest

  ROOT = File.expand_path("../..", __dir__)
  HAPROXY = ENV.fetch("HAPROXY", "haproxy")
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

  def free_port
    server = TCPServer.new("127.0.0.1", 0)
    port = server.local_address.ip_port
    server.close
    port
  end

  def wait_for_port(port)
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 8
    begin
      TCPSocket.new("127.0.0.1", port).close
    rescue SystemCallError
      raise "nothing listens on #{port}" if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline

      sleep 0.02
      retry
    end
  end

  def setup
    @dir = Dir.mktmpdir("tana-tls")
    File.write(File.join(@dir, "app.rb"), APP)
    File.write(File.join(@dir, "chain.pem"), certificates[:chain])
    File.write(File.join(@dir, "key.pem"), certificates[:key])
    @ca = File.join(@dir, "ca.pem")
    File.write(@ca, certificates[:ca].to_pem)
    @tls_port = free_port
    @log = File.join(@dir, "tana.log")
    command = [RbConfig.ruby, "-I", File.join(ROOT, "lib"), File.join(ROOT, "exe/tana"), "serve", File.join(@dir, "app.rb"),
               "--port", @tls_port.to_s, "--tls-cert", File.join(@dir, "chain.pem"), "--tls-key", File.join(@dir, "key.pem"), "--health-path", "/up"]
    @tana = Process.spawn(*command, out: [@log, "a"], err: [:child, :out])
    wait_for_port(@tls_port)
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
    skip "curl is not installed" unless system("curl", "--version", out: File::NULL, err: File::NULL)

    out = curl("--http2", "--cacert", @ca, "-w", "\n%{http_version} %{http_code}", "https://localhost:#{@tls_port}/a?b=1")

    assert_equal "scheme=https :scheme=https path=/a\n2 200", out, File.read(@log)
    assert_equal 300_000, curl("--http2", "--cacert", @ca, "https://localhost:#{@tls_port}/big").bytesize
  end

  # curl with no trust in the test CA refuses the certificate.
  def test_curl_verifies_the_certificate
    skip "curl is not installed" unless system("curl", "--version", out: File::NULL, err: File::NULL)

    out = curl("--http2", "-w", "%{http_code}", "https://localhost:#{@tls_port}/a")

    refute_includes out, "scheme=https"
  end

  # An HTTP/1.1 client gets the 426 that says the server speaks
  # HTTP/2, as on a cleartext listener.
  def test_curl_with_http1_alone_gets_a_426
    skip "curl is not installed" unless system("curl", "--version", out: File::NULL, err: File::NULL)

    out = curl("--http1.1", "--cacert", @ca, "-w", "\n%{http_code}", "https://localhost:#{@tls_port}/a")

    assert_includes out, "This server (Tana) speaks HTTP/2, and the request came as HTTP/1.x."
    assert out.end_with?("\n426"), out
  end

  def haproxy_requests
    assert_equal "scheme=https :scheme=https path=/a\n200", curl("-w", "\n%{http_code}", "http://127.0.0.1:#{@port}/a")
    assert_equal 300_000, curl("http://127.0.0.1:#{@port}/big").bytesize
    statuses = Array.new(20) { curl("-o", File::NULL, "-w", "%{http_code}", "http://127.0.0.1:#{@port}/n") }

    assert_equal ["200"], statuses.uniq
  end

  # HAProxy verifies the certificate of Tana and offers ALPN h2.
  def test_haproxy_backend_with_alpn
    start_haproxy("ssl verify required ca-file #{@ca} sni str(localhost) alpn h2 check check-ssl check-sni localhost check-alpn h2")
    haproxy_requests
  end

  # HAProxy with `proto h2` sends no ALPN extension.
  def test_haproxy_backend_with_proto_h2_and_no_alpn
    start_haproxy("ssl verify required ca-file #{@ca} sni str(localhost) proto h2 check check-ssl check-sni localhost check-proto h2")
    haproxy_requests
  end

  def test_websocket_through_haproxy_over_tls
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
end
