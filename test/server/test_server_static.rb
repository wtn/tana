require "test_helper"
require "tmpdir"
require "fileutils"
require "tana/client"
require "tana/rack"
require "tana/server"
require "tana/server/static"
require "tana/server/reactor"
require "tana/cli/command"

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

    # Small cache budget (~280 bytes): fits 2 entries (~120B each), evicts 1st when 3rd arrives.
    app = Tana::Server::Static.new(inner, cache_bytes: 280)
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

      # Adding /b and /c evicts /a under the 280-byte cap.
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
end
