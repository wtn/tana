require "test_helper"
require "support/framework_helper"
require "digest"
require "json"

class TestFrameworkClients < Minitest::Test
  include FrameworkTest

  CLIENTS = %w[net_http faraday event_machine curl_h1 curl_h2 async_h1 async_h2].freeze

  FrameworkTest::FRAMEWORKS.each do |framework|
    %w[threaded reactor].product([false, true]).each do |mode, tls|
      define_method("test_#{framework}_#{mode}_#{tls ? "tls" : "cleartext"}") do
        start_app(framework, mode, tls)
        scheme = tls ? "https" : "http"
        results = run_clients(framework, scheme)
        assert_equal %w[before after], results.delete("websocket"), "#{results.fetch("async_h2")} #{File.read(@log)}"
        assert_equal CLIENTS.sort, results.keys.sort
        CLIENTS.each do |client|
          protocol = client.end_with?("_h2") ? "HTTP/2" : "HTTP/1.1"
          rows = results.fetch(client)
          assert_kind_of Array, rows, "#{client} #{rows}"
          expected = [
            [200, ["7", "café au lait", client, "dark"]],
            [201, [160_000, "résumé"]],
            [200, Digest::SHA256.hexdigest("first\n" + ("middle\n" * 10_000) + "last\n")],
            [404, nil],
            [200, ["8", nil, client, "dark"]],
          ]
          if framework == "rails"
            expected << [200, "metal 9 #{client}"] << [200, "data: first\n\ndata: last\n\n"]
          end
          assert_equal expected.map { |code, body| [code, protocol, scheme, body] }, rows, client
        end
      end
    end
  end

  def run_clients(framework, scheme)
    dir = File.join(@dir, "clients")
    Dir.mkdir(dir)
    source = File.expand_path("clients", __dir__)
    env = local_bundle(dir, File.join(source, "clients.gemfile"))
    %w[http_proxy https_proxy all_proxy].each { |key| env[key] = env[key.upcase] = nil }
    File.write(File.join(dir, "ca.pem"), certificates[:ca].to_pem)
    log = File.join(dir, "errors.log")
    pid = Process.spawn(
      env, RbConfig.ruby, "-rbundler/setup", File.join(source, "run.rb"), "#{scheme}://127.0.0.1:#{@port}", framework,
      chdir: dir, out: log, err: [:child, :out],
    )
    waiter = Process.detach(pid)
    unless waiter.join(45)
      Process.kill("KILL", pid)
      waiter.join
      flunk "HTTP clients timed out\n#{File.read(log)}"
    end
    assert_predicate waiter.value, :success?, File.read(log)
    JSON.parse(File.read(File.join(dir, "results.json")))
  end
end
