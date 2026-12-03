require "test_helper"
require "zlib"
require "tana/client"
require "tana/cli/command"

class TestAssetCache < Minitest::Test
  def with_cache(app, compress: false, bytes: 4096)
    config = Tana::Server::Config.new
    config.asset_cache_bytes = bytes
    config.compress = compress
    inner = lambda do |request, response|
      response["cache-control"] = "public, max-age=60, immutable"
      app.call(request, response)
    end
    server = Tana::Server.new(Tana::CLI::Command.wrap_app(inner, config), config)
    port = server.listen_tcp("127.0.0.1", 0)
    server.start
    client = Tana::Client.tcp("127.0.0.1", port)
    client.start
    yield client
  ensure
    client&.close
    server&.stop
  end

  def test_variant_count_has_a_separate_limit
    calls = 0
    app = lambda do |_req, res|
      calls += 1
      res["vary"] = "accept-language"
      res.deliver(calls.to_s)
    end
    with_cache(app, bytes: 1_048_576) do |client|
      33.times { |i| client.request("GET", "/", [["accept-language", "v#{i}"]]) }
      assert_equal "33", client.request("GET", "/", [["accept-language", "v32"]]).body
      assert_equal "34", client.request("GET", "/", [["accept-language", "v0"]]).body
    end
  end

  def test_long_cache_control_bypasses_the_cache
    calls = 0
    app = lambda do |_req, res|
      calls += 1
      res["etag"] = "\"v\""
      res.deliver(calls.to_s)
    end
    with_cache(app) do |client|
      long = "a," * 600
      assert_equal "1", client.request("GET", "/", [["cache-control", long]]).body
      assert_equal "2", client.request("GET", "/").body
      assert_equal "3", client.request("GET", "/", [["cache-control", long]]).body
      assert_equal "2", client.request("GET", "/").body
      assert_equal 304, client.request("GET", "/", [["if-none-match", "\"v\""]]).status
      assert_equal 200, client.request("GET", "/", [["if-none-match", ("\"x\"," * 300) + "\"v\""]]).status
    end
  end

  def test_authorities_have_separate_entries
    app = ->(req, res) { res.deliver(req.authority) }
    with_cache(app) do |client|
      %w[first.test second.test].each do |host|
        assert_equal host, client.request("GET", "/", [[":authority", host]]).body
      end
    end
  end

  def test_vary_selects_the_requested_language
    app = lambda do |req, res|
      res["vary"] = "Accept-Language"
      res.deliver(req["accept-language"])
    end
    with_cache(app) do |client|
      %w[en fr].each do |language|
        assert_equal language, client.request("GET", "/", [["accept-language", language]]).body
      end
    end
  end

  def test_explicit_gzip_refusal_overrides_wildcard_on_cache_hit
    body = "a" * 2048
    app = lambda do |_req, res|
      res["content-type"] = "text/plain"
      res.deliver(body)
    end
    with_cache(app, compress: true) do |client|
      first = client.request("GET", "/", [["accept-encoding", "gzip"]])
      assert_equal "gzip", first.fields["content-encoding"]
      second = client.request("GET", "/", [["accept-encoding", "gzip;q=0, *;q=1"]])
      assert_nil second.fields["content-encoding"]
      assert_equal body, second.body
    end
  end

  def test_head_miss_cannot_replace_get_body
    app = ->(req, res) { res.deliver(req.request_method == "HEAD" ? "" : "payload") }
    with_cache(app) do |client|
      assert_equal 200, client.request("HEAD", "/").status
      assert_equal "payload", client.request("GET", "/").body
    end
  end

  def test_zero_max_age_requires_revalidation
    assert_revalidated("public, max-age=0, immutable")
  end

  def test_shared_max_age_overrides_max_age
    assert_revalidated("public, max-age=60, s-maxage=0, immutable")
  end

  def test_mutable_public_response_without_immutable_is_not_cached
    assert_revalidated("public, max-age=60")
  end

  def test_unsafe_post_invalidates_cached_variants
    version = 1
    app = lambda do |req, res|
      version += 1 if req.request_method == "POST"
      res.deliver("v#{version}")
    end
    with_cache(app) do |client|
      assert_equal "v1", client.request("GET", "/item").body
      assert_equal "v1", client.request("GET", "/item").body
      assert_equal "v2", client.request("POST", "/item").body
      assert_equal "v2", client.request("GET", "/item").body
    end
  end

  def test_request_no_cache_bypasses_cached_entry
    calls = 0
    app = lambda do |_req, res|
      calls += 1
      res.deliver("v#{calls}")
    end
    with_cache(app) do |client|
      assert_equal "v1", client.request("GET", "/refresh").body
      assert_equal "v1", client.request("GET", "/refresh").body
      assert_equal "v2", client.request("GET", "/refresh", [["cache-control", "no-cache"]]).body
    end
  end

  def test_identity_refusal_fetches_gzip_after_uncompressed_prime
    body = "a" * 2048
    app = lambda do |_req, res|
      res["content-type"] = "text/plain"
      res.deliver(body)
    end
    with_cache(app, compress: true) do |client|
      first = client.request("GET", "/asset")
      assert_nil first.fields["content-encoding"]
      assert_includes first.fields["vary"].downcase, "accept-encoding"

      second = client.request("GET", "/asset", [["accept-encoding", "gzip, identity;q=0"]])
      assert_equal "gzip", second.fields["content-encoding"]
      assert_equal body, Zlib.gunzip(second.body)
    end
  end

  def test_vary_distinguishes_absent_header_from_empty_header
    app = lambda do |req, res|
      res["vary"] = "X-Mode"
      res.deliver(req["x-mode"].nil? ? "absent" : "empty:#{req["x-mode"]}")
    end
    with_cache(app) do |client|
      assert_equal "absent", client.request("GET", "/mode").body
      assert_equal "empty:", client.request("GET", "/mode", [["x-mode", ""]]).body
    end
  end

  def test_not_modified_304_preserves_vary_cache_control_and_etag
    body = "z" * 2048
    app = lambda do |_req, res|
      res["content-type"] = "text/plain"
      res["etag"] = "\"v1\""
      res.deliver(body)
    end
    with_cache(app, compress: true) do |client|
      first = client.request("GET", "/meta", [["accept-encoding", "gzip"]])
      assert_equal 200, first.status
      etag = first.fields["etag"]

      second = client.request("GET", "/meta", [["accept-encoding", "gzip"], ["if-none-match", etag]])
      assert_equal 304, second.status
      assert_equal etag, second.fields["etag"]
      assert_includes second.fields["vary"].downcase, "accept-encoding"
      assert_includes second.fields["cache-control"].downcase, "immutable"
    end
  end

  def assert_revalidated(policy)
    calls = 0
    app = lambda do |_req, res|
      calls += 1
      res["cache-control"] = policy
      res.deliver(calls.to_s)
    end
    with_cache(app) do |client|
      assert_equal "1", client.request("GET", "/").body
      assert_equal "2", client.request("GET", "/").body
    end
  end

  def test_empty_entries_with_long_keys_consume_cache_space
    calls = 0
    app = lambda do |_req, res|
      calls += 1
      res["x-call"] = calls.to_s
      res.deliver("")
    end
    with_cache(app) do |client|
      prefix = "/?q=" + "x" * 512
      10.times do |i|
        assert_equal (i + 1).to_s, client.request("GET", "#{prefix}#{i}").fields["x-call"]
      end
      assert_equal "11", client.request("GET", "#{prefix}0").fields["x-call"]
    end
  end

  def test_small_entries_are_charged_for_their_objects
    calls = 0
    app = lambda do |_, response|
      calls += 1
      response.deliver("x")
    end
    with_cache(app, bytes: 10_000) do |client|
      20.times { |i| client.request("GET", "/#{i}") }
      calls = 0
      20.times { |i| client.request("GET", "/#{19 - i}") }
      assert_includes 8..14, calls
    end
  end
end
