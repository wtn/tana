require "test_helper"
require "zlib"
require "tana/client"
require "tana/rack"
require "tana/server"
require "tana/server/compress"
require "tana/server/static"
require "tana/server/http1"
require "tana/server/reactor"
require "tana/cli/command"

class TestServerCompress < Minitest::Test
  def test_compress_accepts_gzip_parsing
    fields = lambda do |val|
      block = Tana::HTTP2::HPACK::Block.new
      block.add_strings("accept-encoding", val) if val
      Tana::Fields.new(block)
    end

    assert Tana::Server::Compress.accepts_gzip?(fields.call("gzip, deflate, br"))
    assert Tana::Server::Compress.accepts_gzip?(fields.call("br, GZIP;q=0.8"))
    assert Tana::Server::Compress.accepts_gzip?(fields.call("*"))
    refute Tana::Server::Compress.accepts_gzip?(fields.call("br, zstd"))
    refute Tana::Server::Compress.accepts_gzip?(fields.call("gzip;q=0"))
    refute Tana::Server::Compress.accepts_gzip?(fields.call("gzip;q=0.000, *;q=0"))
    refute Tana::Server::Compress.accepts_gzip?(fields.call(nil))
  end

  def test_encoding_limits_apply_to_combined_fields
    fields = Tana::Fields.new(Tana::HTTP2::HPACK::Block.new)
    fields.add("accept-encoding", "gzip")
    fields.add("accept-encoding", "x" * 1018)
    assert Tana::Server::Compress.accepts_gzip?(fields)
    fields.set("accept-encoding", "gzip," + "x" * 1020)
    refute Tana::Server::Compress.accepts_gzip?(fields)
    fields.set("accept-encoding", "x," * 31 + "gzip")
    assert Tana::Server::Compress.accepts_gzip?(fields)
    fields.add("accept-encoding", "br")
    refute Tana::Server::Compress.accepts_gzip?(fields)
    assert Tana::Server::Compress.accepts_encoding?(fields, "identity")
    fields.set("accept-encoding", "*, GZip ; Q = 0, identity;q=0")
    refute Tana::Server::Compress.accepts_gzip?(fields)
    refute Tana::Server::Compress.accepts_encoding?(fields, "identity")
    assert Tana::Server::Compress.accepts_encoding?(fields, "br")
  end

  def test_encoding_result_is_shared_across_cache_store_and_fetch
    fields = Tana::Fields.new(Tana::HTTP2::HPACK::Block.new)
    fields.add("accept-encoding", "gzip, br")
    request = Tana::Request.new(fields, Tana::Body.new(nil, 0))
    cache = Tana::Server::Static::AssetCache.new(1024)
    cache.store("asset", request, 200, [], "data", nil, "br", ["accept-encoding"], 60)
    fields.define_singleton_method(:get) { |_| raise "repeated header lookup" }
    assert_equal "data", cache.fetch("asset", request).body
  end

  def test_cache_miss_skips_encoding_negotiation
    cache = Tana::Server::Static::AssetCache.new(1024)
    assert_nil cache.fetch("missing", Object.new)
  end

  def test_compresses_large_compressible_responses_and_skips_small_or_binary
    big_json = "{\"items\":[#{(1..100).map { |i| "{\"id\":#{i},\"name\":\"item-#{i}\"}" }.join(",")}]}"
    small_json = "{\"ok\":true}"
    binary_blob = "0" * 4096

    inner = lambda do |request, response|
      case request.path
      when "/big"
        response["content-type"] = "application/json; charset=utf-8"
        response["etag"] = "\"abc123\""
        response.deliver(big_json)
      when "/small"
        response["content-type"] = "application/json"
        response.deliver(small_json)
      when "/bin"
        response["content-type"] = "image/png"
        response.deliver(binary_blob)
      when "/notransform"
        response["content-type"] = "text/plain"
        response["cache-control"] = "public, no-transform"
        response.deliver("hello world " * 200)
      when "/preencoded"
        response["content-type"] = "text/plain"
        response["content-encoding"] = "br"
        response.deliver("already-br-" * 200)
      end
    end

    app = Tana::Server::Compress.new(inner, min_size: 256)
    server = Tana::Server.new(app)
    port = server.listen_tcp("127.0.0.1", 0)
    server.start

    begin
      client = Tana::Client.tcp("127.0.0.1", port)
      client.start

      # Compresses big JSON when client accepts gzip, weakens strong ETag, adds Vary.
      r1 = client.request("GET", "/big", [["accept-encoding", "gzip, br"]])
      assert_equal 200, r1.status
      assert_equal "gzip", r1.fields["content-encoding"]
      assert_equal "W/\"abc123\"", r1.fields["etag"]
      assert_includes r1.fields["vary"].downcase, "accept-encoding"
      assert_operator r1.body.bytesize, :<, big_json.bytesize
      assert_equal big_json, Zlib.gunzip(r1.body)

      # Does NOT compress when client omits Accept-Encoding.
      r2 = client.request("GET", "/big")
      assert_equal 200, r2.status
      assert_nil r2.fields["content-encoding"]
      assert_equal "\"abc123\"", r2.fields["etag"]
      assert_equal big_json, r2.body

      # Skips small responses below min_size.
      r3 = client.request("GET", "/small", [["accept-encoding", "gzip"]])
      assert_nil r3.fields["content-encoding"]
      assert_equal small_json, r3.body

      # Skips incompressible content types.
      r4 = client.request("GET", "/bin", [["accept-encoding", "gzip"]])
      assert_nil r4.fields["content-encoding"]
      assert_equal binary_blob, r4.body

      # Respects Cache-Control: no-transform.
      r5 = client.request("GET", "/notransform", [["accept-encoding", "gzip"]])
      assert_nil r5.fields["content-encoding"]

      # Does not double-compress already encoded responses.
      r6 = client.request("GET", "/preencoded", [["accept-encoding", "gzip"]])
      assert_equal "br", r6.fields["content-encoding"]

      client.close
    ensure
      server.stop
    end
  end

  def test_compress_works_with_rack_adapter_and_cli_option
    payload = "hello rack " * 200
    rack_app = lambda do |_env|
      [200, { "content-type" => "text/html; charset=utf-8" }, [payload]]
    end
    app = Tana::Server::Compress.new(Tana::Rack::Adapter.new(rack_app), min_size: 256)
    reactor = Tana::Server::Reactor.new(app)
    port = reactor.listen_tcp("127.0.0.1", 0)
    reactor.start

    begin
      client = Tana::Client.tcp("127.0.0.1", port)
      client.start
      resp = client.request("GET", "/", [["accept-encoding", "gzip"]])
      assert_equal 200, resp.status
      assert_equal "gzip", resp.fields["content-encoding"]
      assert_equal payload, Zlib.gunzip(resp.body)
      client.close
    ensure
      reactor.stop
    end

    opts = Tana::CLI::Command.parse(["--compress"])
    config = Tana::CLI::Command.configure_app(Tana::Server::Config.new, opts, nil)
    assert_equal true, config.compress
  end

  def test_cli_serve_rack_ru_with_compress_does_not_fail_on_error_hook
    require "tmpdir"
    Dir.mktmpdir("tana-ru-compress") do |dir|
      ru = File.join(dir, "config.ru")
      sock = File.join(dir, "app.sock")
      File.write(ru, <<~RUBY)
        run lambda { |_env| [200, { "content-type" => "text/plain" }, ["hello " * 200]] }
      RUBY
      exe = File.expand_path("../../exe/tana", __dir__)
      lib = File.expand_path("../../lib", __dir__)
      pid = spawn(RbConfig.ruby, "-I#{lib}", exe, "serve", ru, "--compress", "--unix", sock, "--timeslice", "0", out: File::NULL, err: File::NULL)
      begin
        deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 5.0
        sleep(0.02) until File.socket?(sock) || Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
        assert File.socket?(sock), "expected tana serve config.ru --compress to listen"

        client = Tana::Client.unix(sock)
        client.start
        resp = client.request("GET", "/", [["accept-encoding", "gzip"]])
        assert_equal 200, resp.status
        assert_equal "gzip", resp.fields["content-encoding"]
        assert_equal "hello " * 200, Zlib.gunzip(resp.body)
        client.close
      ensure
        begin
          Process.kill("TERM", pid)
        rescue Errno::ESRCH
          nil
        end
        begin
          Process.waitpid(pid)
        rescue Errno::ECHILD
          nil
        end
      end
    end
  end
end
