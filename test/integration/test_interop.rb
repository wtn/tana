require "test_helper"
require "support/tls_helper"
require "open3"
require "tmpdir"
require "tana/server"
require "tana/server/http1"
require "tana/server/tls"

class TestInterop < Minitest::Test
  include TLSTest

  def setup
    @dir = Dir.mktmpdir("tana-interop")
    @ca = File.join(@dir, "ca.pem")
    File.write(@ca, certificates[:ca].to_pem)
    @server = Tana::Server.new(lambda do |request, response|
      response.deliver("#{request.http_version} #{request.body.read_all.bytesize}")
    end)
    Tana::Server::HTTP1.enable(@server)
    tls = Tana::Server::TLS
    context = tls.context(certificates[:chain], certificates[:key])
    port = tls.listen(@server, "127.0.0.1", 0, context)
    @url = "https://127.0.0.1:#{port}/"
    @plain = "http://127.0.0.1:#{@server.listen_tcp("127.0.0.1", 0)}/"
    @server.start
  end

  def teardown
    @server&.stop
    FileUtils.remove_entry(@dir) if @dir
  end

  def run_tool(*args)
    output, status = Open3.capture2e(*args)
    assert_predicate status, :success?, output
    output
  rescue Errno::ENOENT
    skip "#{args.first} is unavailable"
  end

  def test_h2load
    output = run_tool("h2load", "-n", "256", "-c", "2", "-m", "8", @url)
    assert_includes output, "256 succeeded, 0 failed, 0 errored, 0 timeout"
    assert_includes output, "256 2xx"
  end

  def test_nghttp
    path = File.join(@dir, "body")
    File.write(path, "x" * 1_200_000)
    output = run_tool("nghttp", "-y", "-d", path, @url)
    assert_includes output, "HTTP/2 1200000"
  end

  def test_node_fetch
    output = run_tool("node", "-e", <<~JS, @plain)
      fetch(process.argv[1], {method: "POST", body: "x".repeat(100000)})
        .then(r => r.text()).then(console.log)
    JS
    assert_equal "HTTP/1.1 100000", output.strip
  end

  def test_httpx
    python = ENV.fetch("PYTHON", "python3")
    skip "httpx with h2 unavailable" unless system(python, "-c", "import httpx, h2", err: File::NULL)

    output = run_tool(python, "-c", <<~PY, @url, @ca)
      import httpx, ssl, sys
      with httpx.Client(http2=True, verify=ssl.create_default_context(cafile=sys.argv[2]), trust_env=False) as client:
          print(client.post(sys.argv[1], content=b"x"*1200000).text)
          print(client.get(sys.argv[1]).text)
    PY
    assert_equal ["HTTP/2 1200000", "HTTP/2 0"], output.lines.map(&:strip)
  end

  def test_go_http
    file = File.join(@dir, "client.go")
    File.write(file, <<~GO)
      package main
      import ("crypto/x509"; "crypto/tls"; "net/http"; "fmt"; "os"; "io")
      func main() {
        ca, err := os.ReadFile(os.Args[2])
        if err != nil { panic(err) }
        roots := x509.NewCertPool()
        roots.AppendCertsFromPEM(ca)
        c := http.Client{Transport: &http.Transport{ForceAttemptHTTP2: true, TLSClientConfig: &tls.Config{RootCAs: roots}}}
        r, err := c.Get(os.Args[1])
        if err != nil { panic(err) }
        defer r.Body.Close()
        fmt.Print(r.Proto, " ")
        io.Copy(os.Stdout, r.Body)
      }
    GO
    assert_equal "HTTP/2.0 HTTP/2 0", run_tool("go", "run", file, @url, @ca)
  end
end
