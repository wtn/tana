require "test_helper"
require "socket"
require "tmpdir"
require "tana/server"
require "tana/server/http1"

class TestSendFilePrecompressed < Minitest::Test
  include TanaTest

  def setup
    @dir = Dir.mktmpdir("tana-precomp")
    @original = "console.log('hello world');\n" * 10
    @gz_bytes = "GZIP_PAYLOAD_BYTES".b
    @br_bytes = "BROTLI_PAYLOAD_BYTES".b
    @zst_bytes = "ZSTD_PAYLOAD_BYTES".b
    File.binwrite(File.join(@dir, "app.js"), @original)
    File.binwrite(File.join(@dir, "app.js.gz"), @gz_bytes)
    File.binwrite(File.join(@dir, "app.js.br"), @br_bytes)
    File.binwrite(File.join(@dir, "app.js.zst"), @zst_bytes)
    File.binwrite(File.join(@dir, "plain.txt"), "plain text only")
  end

  def teardown
    FileUtils.rm_rf(@dir)
  end

  def make_request(method: "GET", headers: {})
    block = Tana::HTTP2::HPACK::Block.new
    block.add_strings(":method", method)
    block.add_strings(":path", "/app.js")
    headers.each { |k, v| block.add_strings(k, v) }
    Tana::Request.new(Tana::Fields.new(block), Tana::Body.new(nil, 0))
  end

  def capture_response(request, path: "app.js", vary: nil)
    recorded = { status: nil, fields: nil, body: "".b }
    transport = Class.new(Tana::Transport) do
      define_method(:send_head) do |status, fields, _end_stream|
        recorded[:status] = status
        recorded[:fields] = fields
      end
      define_method(:send_data) do |bytes, _end_stream|
        recorded[:body] << bytes
      end
      define_method(:send_response) do |status, fields, body|
        recorded[:status] = status
        recorded[:fields] = fields
        recorded[:body] << body
      end
    end.new
    response = Tana::Response.new(transport, request.request_method == "HEAD")
    response["vary"] = vary if vary
    response.send_file(path, root: @dir, request: request, precompressed: true)
    recorded
  end

  def test_prefers_zstd_then_br_then_gzip_and_sets_headers
    r_zst = capture_response(make_request(headers: { "accept-encoding" => "gzip, br, zstd" }))
    assert_equal 200, r_zst[:status]
    assert_equal "zstd", r_zst[:fields]["content-encoding"]
    assert_equal "text/javascript; charset=utf-8", r_zst[:fields]["content-type"]
    assert_equal "accept-encoding", r_zst[:fields]["vary"]
    assert_equal @zst_bytes, r_zst[:body]

    r_br = capture_response(make_request(headers: { "accept-encoding" => "gzip, br" }))
    assert_equal "br", r_br[:fields]["content-encoding"]
    assert_equal @br_bytes, r_br[:body]

    r_gz = capture_response(make_request(headers: { "accept-encoding" => "gzip, br;q=0" }))
    assert_equal "gzip", r_gz[:fields]["content-encoding"]
    assert_equal @gz_bytes, r_gz[:body]

    r_none = capture_response(make_request(headers: { "accept-encoding" => "identity" }))
    assert_nil r_none[:fields]["content-encoding"]
    assert_equal "accept-encoding", r_none[:fields]["vary"]
    assert_equal @original, r_none[:body]
  end

  def test_merges_existing_vary_header_and_uses_distinct_etags
    r_raw = capture_response(make_request(headers: {}), vary: "origin")
    assert_equal "origin, accept-encoding", r_raw[:fields]["vary"]

    r_br = capture_response(make_request(headers: { "accept-encoding" => "br" }))
    refute_equal r_raw[:fields]["etag"], r_br[:fields]["etag"]

    # Raw ETag does not match br variant.
    r_miss = capture_response(make_request(headers: { "accept-encoding" => "br", "if-none-match" => r_raw[:fields]["etag"] }))
    assert_equal 200, r_miss[:status]

    # Matching br ETag returns 304.
    r_hit = capture_response(make_request(headers: { "accept-encoding" => "br", "if-none-match" => r_br[:fields]["etag"] }))
    assert_equal 304, r_hit[:status]
  end

  def test_ignores_symlink_sidecar
    outside = File.join(@dir, "secret.txt")
    File.binwrite(outside, "SECRET")
    File.symlink(outside, File.join(@dir, "plain.txt.gz"))

    res = capture_response(make_request(headers: { "accept-encoding" => "gzip" }), path: "plain.txt")
    assert_equal 200, res[:status]
    assert_nil res[:fields]["content-encoding"]
    assert_equal "plain text only", res[:body]
  end

  def test_http1_cleartext_sendfile_full_range_and_keep_alive
    big_path = File.join(@dir, "big.bin")
    big_data = ((0..255).map(&:chr).join * 400).b # 102,400 bytes (> 64KB chunk)
    File.binwrite(big_path, big_data)

    dir = @dir
    app = lambda do |request, response|
      if request.path == "/big"
        response.send_file("big.bin", root: dir, request: request)
      else
        response.deliver("ok")
      end
    end

    server = Tana::Server.new(app)
    Tana::Server::HTTP1.enable(server)
    port = server.listen_tcp("127.0.0.1", 0)
    server.start
    begin
      sock = TCPSocket.new("127.0.0.1", port)
      sock.timeout = 5.0

      # 1. Full file via IO.copy_stream (sendfile) on keep-alive connection.
      sock.write("GET /big HTTP/1.1\r\nHost: localhost\r\n\r\n")
      head, rest = read_http1_response(sock)
      assert_includes head, "HTTP/1.1 200 OK"
      assert_equal big_data.bytesize, rest.bytesize
      assert_equal big_data, rest

      # 2. Byte range via IO.copy_stream on same keep-alive connection.
      sock.write("GET /big HTTP/1.1\r\nHost: localhost\r\nRange: bytes=1000-2999\r\n\r\n")
      head2, rest2 = read_http1_response(sock)
      assert_includes head2, "HTTP/1.1 206 Partial Content"
      assert_equal big_data.byteslice(1000, 2000), rest2

      # 3. Subsequent normal response on same keep-alive connection.
      sock.write("GET /ping HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n")
      head3, rest3 = read_http1_response(sock)
      assert_includes head3, "HTTP/1.1 200 OK"
      assert_equal "ok", rest3
      sock.close
    ensure
      server.stop(1.0)
    end
  end

  def read_http1_response(sock)
    buf = "".b
    until buf.include?("\r\n\r\n")
      buf << sock.readpartial(4096)
    end
    split = buf.index("\r\n\r\n")
    head = buf.byteslice(0, split)
    body = buf.byteslice(split + 4, buf.bytesize - split - 4)
    cl = head.lines.find { |l| l.downcase.start_with?("content-length:") }
    want = cl ? cl.split(":", 2)[1].strip.to_i : 0
    while body.bytesize < want
      body << sock.readpartial(16_384)
    end
    [head, body]
  end
end
