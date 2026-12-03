require "support/rails_helper"
require "test_helper"
require "support/nginx_helper"
require "support/tls_helper"
require "fileutils"
require "json"
require "net/http"
require "securerandom"
require "tmpdir"

class TestRailsProduction < Minitest::Test
  include RailsTest
  include NginxTest
  include TLSTest

  ROOT = File.expand_path("../..", __dir__)
  UNBUNDLED = ENV.keys.grep(/\ABUNDLE|\ARUBYOPT\z|\ARUBYLIB\z/).to_h { |key| [key, nil] }.freeze
  CSS = "body { color: #234567; }\n".freeze

  def setup
    skip "nginx is not installed" unless system(NGINX, "-v", out: File::NULL, err: File::NULL)

    @dir = Dir.mktmpdir("tana-production", "/tmp")
    @log = File.join(@dir, "server.log")
    @env = UNBUNDLED.merge("RAILS_ENV" => "production", "SECRET_KEY_BASE" => SecureRandom.hex(64))
    generate_app
  end

  def teardown
    [@nginx, @tana].compact.each do |pid|
      Process.kill("TERM", pid)
      Process.wait(pid)
    rescue Errno::ESRCH, Errno::ECHILD
      nil
    end
    FileUtils.remove_entry(@dir) if @dir
  end

  def generate_app
    flags = %w[
      --minimal --skip-bundle --skip-git --skip-test --skip-system-test
      --skip-docker --skip-kamal --skip-thruster --skip-ci --skip-rubocop --skip-brakeman
      --skip-bundler-audit --skip-javascript --skip-active-record --quiet
    ]
    generate_rails_app("site", *flags, version: "8.1.4.1")

    File.open(File.join(@app, "config/environments/production.rb"), "a") do |file|
      file.puts <<~CONFIG
        Rails.application.configure do
          config.force_ssl = true
          config.assume_ssl = ENV["ASSUME_SSL"] == "1"
          config.public_file_server.enabled = ENV["RAILS_STATIC"] == "1"
        end
      CONFIG
    end
    File.write(File.join(@app, "app/controllers/probes_controller.rb"), <<~CONTROLLER)
      class ProbesController < ApplicationController
        def show
          cookies[:probe] = "production"
          render json: { ssl: request.ssl?, url: probe_url, asset: helpers.asset_path("probe.css") }
        end
      end
    CONTROLLER
    File.write(File.join(@app, "config/routes.rb"), <<~ROUTES)
      Rails.application.routes.draw do
        get "/probe", to: "probes#show", as: :probe
      end
    ROUTES
    File.write(File.join(@app, "public/probe.txt"), "mutable")
    File.write(File.join(@app, "app/assets/stylesheets/probe.css"), CSS)
    output = IO.popen(@env, %w[bundle exec rails assets:precompile], chdir: @app, err: [:child, :out], &:read)
    assert_predicate $?, :success?, output
  end

  def start_site(assume_ssl:, rails_static:)
    @backend = free_port
    command = [
      "bundle", "exec", "ruby", "-I", File.join(ROOT, "lib"), File.join(ROOT, "exe/tana"),
      "serve", "config.ru", "--h1", "--port", @backend.to_s,
    ]
    command.concat(%w[--trust-proxy 127.0.0.1 --proxy-header x-forwarded-for --proxy-scheme]) unless assume_ssl
    command.concat(%w[--public public]) unless rails_static
    env = @env.merge("ASSUME_SSL" => assume_ssl ? "1" : "0", "RAILS_STATIC" => rails_static ? "1" : "0")
    @tana = Process.spawn(env, *command, chdir: @app, out: [@log, "a"], err: [:child, :out])
    wait_for_port(@backend, timeout: 30)

    File.write(File.join(@dir, "chain.pem"), certificates[:chain])
    File.write(File.join(@dir, "key.pem"), certificates[:key])
    @port = free_port
    start_nginx(@port, <<~CONF, tls: true)
      ssl_certificate chain.pem;
      ssl_certificate_key key.pem;
      location /reference/assets/ {
        alias #{@app}/public/assets/;
        add_header Cache-Control "public, max-age=31536000, immutable";
      }
      location / {
        proxy_pass http://127.0.0.1:#{@backend};
        proxy_http_version 1.1;
        proxy_set_header Host $http_host;
        proxy_set_header X-Forwarded-For $remote_addr;
        proxy_set_header X-Forwarded-Proto #{assume_ssl ? '""' : '$scheme'};
      }
    CONF
  end

  def https(path, headers = {})
    http = Net::HTTP.new("localhost", @port, nil)
    http.ipaddr = "127.0.0.1"
    http.use_ssl = true
    http.cert_store = OpenSSL::X509::Store.new.tap { |store| store.add_cert(certificates[:ca]) }
    http.read_timeout = 10
    http.get(path, headers)
  end

  def check_site(rails_static:)
    response = https("/probe")
    assert_equal "200", response.code, File.read(@log)
    assert_match(/max-age=[1-9]\d*/, response["strict-transport-security"])
    assert_match(/probe=production;.*\bsecure\b/i, response["set-cookie"])
    data = JSON.parse(response.body)
    assert_equal true, data["ssl"]
    assert_equal "https://localhost:#{@port}/probe", data["url"]
    assert_match(%r{\A/assets/probe-[0-9a-f]+\.css\z}, data["asset"])

    manifest = JSON.parse(File.read(File.join(@app, "public/assets/.manifest.json")))
    entry = manifest.fetch("probe.css")
    digest = entry.is_a?(Hash) ? entry.fetch("digested_path") : entry
    assert_equal "/assets/#{digest}", data["asset"]
    asset = https(data["asset"])
    assert_equal "200", asset.code, File.read(@log)
    assert_equal CSS, asset.body
    assert_equal "text/css", asset.content_type
    if rails_static
      assert_nil asset["etag"]
    else
      cached = https(data["asset"], "If-None-Match" => asset.fetch("etag"))
      assert_equal "304", cached.code
      assert_equal asset["etag"], cached["etag"]
    end
    assert_equal "304", https(data["asset"], "If-Modified-Since" => asset.fetch("last-modified")).code
    range = https(data["asset"], "Range" => "bytes=0-3")
    assert_equal ["206", "body"], [range.code, range.body]
    mutable = https("/probe.txt")
    assert_equal "200", mutable.code
    refute_includes mutable["cache-control"].to_s, "immutable"
    asset
  end

  def test_assume_ssl_and_rails_static_files
    start_site(assume_ssl: true, rails_static: true)
    asset = check_site(rails_static: true)
    assert_equal "public, max-age=31556952", asset["cache-control"]
  end

  def test_force_ssl_and_tana_public_directory
    start_site(assume_ssl: false, rails_static: false)
    plain = Net::HTTP.new("127.0.0.1", @backend, nil)
    redirect = plain.get("/probe?from=http", "Host" => "localhost")
    assert_equal "301", redirect.code
    assert_equal "https://localhost/probe?from=http", redirect["location"]
    asset = check_site(rails_static: false)
    assert_nil asset["cache-control"]
    path = JSON.parse(https("/probe").body).fetch("asset")
    reference = "/reference#{path}"
    served = https(reference)
    assert_equal CSS, served.body
    assert_equal "public, max-age=31536000, immutable", served["cache-control"]
    ["bytes=1-4", "bytes=-4", "bytes=#{CSS.bytesize}-"].each do |range|
      direct = https(reference, "Range" => range)
      proxied = https(path, "Range" => range)
      assert_equal direct.code, proxied.code
      assert_equal direct["content-range"], proxied["content-range"]
      assert_equal direct.body, proxied.body if direct.code == "206"
    end
    %w[bytes=0-1,5-7 bytes=0-3,2-5].each do |range|
      direct = https(reference, "Range" => range)
      assert_equal "206", direct.code
      assert_equal "multipart/byteranges", direct.content_type
      proxied = https(path, "Range" => range)
      assert_equal ["200", CSS], [proxied.code, proxied.body]
    end
  end
end
