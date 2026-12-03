require "test_helper"
require "tmpdir"
require "fileutils"
require "tana/client"
require "tana/rack"
require "tana/server"
require "tana/server/app_stack"
require "tana/server/static"
require "tana/server/reactor"
require "tana/cli/command"
require "tana/testing/transport"

class TestServerStatic < Minitest::Test
  def setup
    @dir = Dir.mktmpdir("tana-static")
    @pub = File.join(@dir, "public")
    FileUtils.mkdir_p(File.join(@pub, "assets"))
    File.write(File.join(@pub, "assets", "app.js"), "console.log('hello');\n")
    File.write(File.join(@pub, "assets", "app.js.br"), "BROTLI_BYTES")
    @secret = File.join(@dir, "secret.txt")
    File.write(@secret, "top-secret")
    @download = File.join(@dir, "report.csv")
    File.write(@download, "a,b\n1,2\n")
  end

  def teardown
    FileUtils.remove_entry(@dir) if @dir && Dir.exist?(@dir)
  end

  def test_public_dir_serves_static_precompressed_and_blocks_traversal
    fallback_hits = 0
    inner = lambda do |request, response|
      fallback_hits += 1
      response.deliver("app:#{request.path}")
    end

    app = Tana::Server::Static.new(inner, root: @pub, precompressed: true)
    server = Tana::Server.new(app)
    port = server.listen_tcp("127.0.0.1", 0)
    server.start

    begin
      client = Tana::Client.tcp("127.0.0.1", port)
      client.start

      # Plain static asset
      r1 = client.request("GET", "/assets/app.js")
      assert_equal 200, r1.status
      assert_equal "text/javascript; charset=utf-8", r1.fields["content-type"]
      assert_equal "console.log('hello');\n", r1.body
      assert_equal 0, fallback_hits

      assert_equal "nosniff", r1.fields["x-content-type-options"]
      stat = File.stat(File.join(@pub, "assets", "app.js"))
      assert_equal "W/\"#{stat.size.to_s(16)}-#{stat.mtime.to_i.to_s(16)}-#{stat.mtime.nsec.to_s(16)}\"", r1.fields["etag"]

      File.write(File.join(@pub, ".env"), "secret")
      File.symlink(".env", File.join(@pub, "alias"))
      FileUtils.mkdir_p(File.join(@pub, ".well-known"))
      File.write(File.join(@pub, ".well-known", "token"), "public")
      %w[/.env /%2eenv /alias].each do |path|
        assert_equal "app:#{path}", client.request("GET", path).body
      end
      assert_equal "public", client.request("GET", "/.well-known/token").body

      # Precompressed brotli sidecar

      r2 = client.request("GET", "/assets/app.js", [["accept-encoding", "br, gzip"]])
      assert_equal 200, r2.status
      assert_equal "br", r2.fields["content-encoding"]
      assert_equal "BROTLI_BYTES", r2.body

      # Path traversal must NOT serve @secret; falls through to app (or 404 from app)
      r3 = client.request("GET", "/../secret.txt")
      refute_equal "top-secret", r3.body
      r4 = client.request("GET", "/%2e%2e/secret.txt")
      refute_equal "top-secret", r4.body

      # Missing static path falls through to app
      r5 = client.request("GET", "/dynamic")
      assert_equal 200, r5.status
      assert_equal "app:/dynamic", r5.body
      assert_operator fallback_hits, :>=, 1

      client.close
    ensure
      server.stop
    end
  end

  def test_ranges_and_validators_select_the_representation
    path = "/assets/app.js"
    app = Tana::Server::Static.new(->(_, response) { response.deliver("fallback") }, root: @pub, precompressed: true)
    server = Tana::Server.new(app)
    port = server.listen_tcp("127.0.0.1", 0)
    server.start
    client = Tana::Client.tcp("127.0.0.1", port)
    client.start
    identity = client.request("GET", path)
    %w[identity br].each do |encoding|
      headers = [["accept-encoding", encoding]]
      full = client.request("GET", path, headers)
      assert_equal "accept-encoding", full.fields["vary"]
      if encoding == "br"
        refute_equal identity.fields["etag"], full.fields["etag"]
        assert_equal 200, client.request("GET", path, headers + [["if-none-match", identity.fields["etag"]]]).status
      end
      [["if-none-match", "etag"], ["if-modified-since", "last-modified"]].each do |condition, field|
        cached = client.request("GET", path, headers + [[condition, full.fields[field]]])
        assert_equal [304, ""], [cached.status, cached.body]
        assert_equal full.fields["etag"], cached.fields["etag"]
        assert_equal "accept-encoding", cached.fields["vary"]
      end
      size = identity.body.bytesize
      partial = client.request("GET", path, headers + [["range", "bytes=1-4"]])
      assert_equal [206, "bytes 1-4/#{size}", identity.body.byteslice(1, 4)], [partial.status, partial.fields["content-range"], partial.body]
      assert_nil partial.fields["content-encoding"]
      assert_equal identity.fields["etag"], partial.fields["etag"]
      invalid = client.request("GET", path, headers + [["range", "bytes=#{size}-"]])
      assert_equal [416, "bytes */#{size}"], [invalid.status, invalid.fields["content-range"]]
      %w[bytes=0-1,5-7 bytes=0-3,2-5].each do |ranges|
        ignored = client.request("GET", path, headers + [["range", ranges]])
        assert_equal [200, identity.body], [ignored.status, ignored.body]
      end
    end
  ensure
    client&.close
    server&.stop
  end

  def test_x_sendfile_streams_file_and_strips_header
    download = @download
    rack_app = lambda do |_env|
      [200, { "content-type" => "text/csv", "x-sendfile" => download }, []]
    end

    app = Tana::Server::Static.new(Tana::Rack::Adapter.new(rack_app), x_sendfile: true)
    reactor = Tana::Server::Reactor.new(app)
    port = reactor.listen_tcp("127.0.0.1", 0)
    reactor.start

    begin
      client = Tana::Client.tcp("127.0.0.1", port)
      client.start

      resp = client.request("GET", "/download")
      assert_equal 200, resp.status
      assert_equal "text/csv", resp.fields["content-type"]
      assert_nil resp.fields["x-sendfile"]
      assert_equal "a,b\n1,2\n", resp.body

      client.close
    ensure
      reactor.stop
    end
  end

  def test_bounded_asset_cache_hits_memory_and_evicts_lru
    hits = 0
    inner = lambda do |request, response|
      hits += 1
      response["content-type"] = "text/plain"
      if request.path == "/private"
        response["cache-control"] = "private, max-age=60"
      else
        response["cache-control"] = "public, max-age=60, immutable"
        response["etag"] = "\"v1-#{request.path}\""
      end
      response.deliver("body:#{request.path}:#{hits}:#{"x" * 100}")
    end

    # Fits 2 entries of about 1,300 bytes with their overhead.
    app = Tana::Server::Static.new(inner, cache_bytes: 3200)
    server = Tana::Server.new(app)
    port = server.listen_tcp("127.0.0.1", 0)
    server.start

    begin
      client = Tana::Client.tcp("127.0.0.1", port)
      client.start

      # First hit computes; second hit comes from memory cache (hits unchanged!).
      r1 = client.request("GET", "/a")
      assert_equal 1, hits
      r2 = client.request("GET", "/a")
      assert_equal 1, hits
      assert_equal r1.body, r2.body

      # Conditional If-None-Match served 304 from cache without calling app.
      r304 = client.request("GET", "/a", [["if-none-match", "\"v1-/a\""]])
      assert_equal 304, r304.status
      assert_equal 1, hits

      # Private responses are never cached.
      client.request("GET", "/private")
      client.request("GET", "/private")
      assert_equal 3, hits

      # Adding /b and /c evicts /a under the 3,200-byte cap.
      client.request("GET", "/b")
      client.request("GET", "/c")
      before = hits
      client.request("GET", "/a")
      assert_equal before + 1, hits

      client.close
    ensure
      server.stop
    end
  end

  def test_cli_parses_public_x_sendfile_and_asset_cache_mb
    opts = Tana::CLI::Command.parse([
      "--public", @pub,
      "--x-sendfile",
      "--x-sendfile-root", @dir,
      "--asset-cache-mb", "32",
    ])
    config = Tana::CLI::Command.configure_app(Tana::Server::Config.new, opts, nil)
    assert_equal @pub, config.public_dir
    assert_equal true, config.x_sendfile
    assert_equal @dir, config.x_sendfile_root
    assert_equal 32 * 1_048_576, config.asset_cache_bytes
  end

  def test_public_prefix_limits_static_lookup_to_one_url_subtree
    File.write(File.join(@pub, "catalog"), "file")
    File.write(File.join(@pub, "assets-old"), "file")
    opts = Tana::CLI::Command.parse(["--public", @pub, "--public-prefix", "/assets/"])
    config = Tana::CLI::Command.configure_app(Tana::Server::Config.new, opts, nil)
    app = Tana::Server::AppStack.wrap(->(req, res) { res.deliver("app:#{req.path}") }, config)
    server = Tana::Server.new(app)
    port = server.listen_tcp("127.0.0.1", 0)
    server.start
    client = Tana::Client.tcp("127.0.0.1", port)
    client.start
    %w[/catalog /assets-old /assets/missing].each do |path|
      assert_equal "app:#{path}", client.request("GET", path).body
    end
    %w[/assets/app.js /%61ssets/app.js].each do |path|
      assert_equal "console.log('hello');\n", client.request("GET", path).body
    end
    File.write(File.join(@pub, "assets", "missing"), "new")
    assert_equal "new", client.request("GET", "/assets/missing").body
    File.write(File.join(@pub, "assets", "café.txt"), "coffee")
    assert_equal "coffee", client.request("GET", "/assets/caf%C3%A9.txt").body
    assert_equal 200, client.request("HEAD", "/assets/app.js").status
    assert_equal "BROTLI_BYTES", client.request("GET", "/assets/app.js", [["accept-encoding", "br"]]).body
  ensure
    client&.close
    server&.stop
  end

  def test_public_prefix_requires_a_directory_and_an_absolute_path_with_trailing_slash
    app = ->(_, res) { res.deliver("ok") }
    config = Tana::Server::Config.new
    config.public_prefix = "/assets/"
    assert_raises(ArgumentError) { Tana::Server::AppStack.wrap(app, config) }
    config.public_dir = @pub
    ["", "assets/", "/assets"].each do |prefix|
      config.public_prefix = prefix
      assert_raises(ArgumentError) { Tana::Server::AppStack.wrap(app, config) }
    end
  end

  def test_x_sendfile_root_confines_downloads_and_blocks_symlinks
    allowed_dir = File.join(@dir, "downloads")
    FileUtils.mkdir_p(allowed_dir)
    ok_file = File.join(allowed_dir, "ok.txt")
    File.write(ok_file, "safe-data")
    escape_link = File.join(allowed_dir, "escape.txt")
    File.symlink(@secret, escape_link)

    secret = @secret
    rack_app = lambda do |env|
      target =
        case env["PATH_INFO"]
        when "/ok" then ok_file
        when "/outside" then secret
        when "/symlink" then escape_link
        end
      [200, { "content-type" => "text/plain", "x-sendfile" => target }, []]
    end

    app = Tana::Server::Static.new(
      Tana::Rack::Adapter.new(rack_app),
      x_sendfile: true,
      x_sendfile_root: allowed_dir,
    )
    server = Tana::Server.new(app)
    port = server.listen_tcp("127.0.0.1", 0)
    server.start

    begin
      client = Tana::Client.tcp("127.0.0.1", port)
      client.start

      r_ok = client.request("GET", "/ok")
      assert_equal 200, r_ok.status
      assert_equal "safe-data", r_ok.body

      r_out = client.request("GET", "/outside")
      assert_equal 403, r_out.status
      assert_equal "", r_out.body

      r_sym = client.request("GET", "/symlink")
      assert_equal 403, r_sym.status
      assert_equal "", r_sym.body

      client.close
    ensure
      server.stop
    end
  end

  def test_missing_public_dir_or_x_sendfile_root_raises_argument_error
    inner = ->(_req, res) { res.deliver("ok") }
    missing = File.join(@dir, "does-not-exist")
    assert_raises(ArgumentError) { Tana::Server::Static.new(inner, root: missing) }
    assert_raises(ArgumentError) { Tana::Server::Static.new(inner, x_sendfile: true, x_sendfile_root: missing) }
  end

  def test_a_missing_x_sendfile_file_is_a_404_that_no_cache_keeps
    calls = 0
    inner = lambda do |_, response|
      calls += 1
      response["cache-control"] = "public, max-age=60, immutable"
      response["etag"] = "\"v1\""
      response["x-sendfile"] = File.join(@dir, "gone")
      response.deliver("")
    end
    server = Tana::Server.new(Tana::Server::Static.new(inner, x_sendfile: true, cache_bytes: 100_000))
    port = server.listen_tcp("127.0.0.1", 0)
    server.start
    client = Tana::Client.tcp("127.0.0.1", port)
    client.start
    2.times do
      response = client.request("GET", "/f")
      assert_equal 404, response.status
      assert_nil response.fields["cache-control"]
      assert_nil response.fields["etag"]
      assert_nil response.fields["x-sendfile"]
    end
    assert_equal 2, calls
  ensure
    client&.close
    server&.stop
  end

  def test_compress_with_x_sendfile_clears_stale_gzip_content_encoding
    uncomp = File.join(@dir, "raw.txt")
    File.binwrite(uncomp, "hello world")
    cfg = Tana::Server::Config.new
    cfg.compress = true
    cfg.compress_min_size = 16
    cfg.x_sendfile = true
    cfg.x_sendfile_root = @dir
    stack = Tana::Server::AppStack.wrap(
      lambda do |_req, res|
        res["x-sendfile"] = uncomp
        res["content-type"] = "text/plain"
        res.deliver("fallback " * 10)
      end,
      cfg,
    )
    tr = Tana::Testing::Transport.new
    req = Tana::Testing.request(tr, "GET", "/raw.txt", [["accept-encoding", "gzip"]])
    stack.call(req, Tana::Response.new(tr, false))
    assert_nil tr["content-encoding"], "Compress + X-Sendfile left Content-Encoding: gzip on uncompressed file"
    assert_equal "hello world", tr.body
  end

  def test_serves_media_mime_types
    File.binwrite(File.join(@pub, "clip.mp4"), "mp4data")
    File.binwrite(File.join(@pub, "song.mp3"), "mp3data")
    static = Tana::Server::Static.new(->(_, res) { res.deliver("app") }, root: @pub)

    tr_mp4 = Tana::Testing::Transport.new
    static.call(Tana::Testing.request(tr_mp4, "GET", "/clip.mp4"), Tana::Response.new(tr_mp4, false))
    assert_equal "video/mp4", tr_mp4["content-type"], "Server::Static served .mp4 as application/octet-stream"

    tr_mp3 = Tana::Testing::Transport.new
    static.call(Tana::Testing.request(tr_mp3, "GET", "/song.mp3"), Tana::Response.new(tr_mp3, false))
    assert_equal "audio/mpeg", tr_mp3["content-type"], "Server::Static served .mp3 as application/octet-stream"
  end

  def test_handles_concurrently_unlinked_public_file_without_raising
    victim = File.join(@pub, "gone.txt")
    File.binwrite(victim, "bye")
    static = Tana::Server::Static.new(
      lambda do |_, res|
        res.status = 404
        res.deliver("fallback-404")
      end,
      root: @pub,
    )
    orig_resolve = static.method(:resolve_public_file)
    static.define_singleton_method(:resolve_public_file) do |raw_path|
      resolved = orig_resolve.call(raw_path)
      File.unlink(resolved) if resolved && File.exist?(resolved)
      resolved
    end

    tr = Tana::Testing::Transport.new
    static.call(Tana::Testing.request(tr, "GET", "/gone.txt"), Tana::Response.new(tr, false))
    assert_equal 404, tr.status
  end
end
