require "test_helper"
require "rack"
require "tana/rack"
require "tana/cli/launch"
require "tana/testing/transport"

# The app files of examples/. The proxy configs of examples/ are run
# by test/integration/test_server_proxies.rb.
class TestExamples < Minitest::Test
  include TanaTest

  EXAMPLES = File.expand_path("../examples", __dir__)

  def test_native_app
    threads = Tana.config.max_threads
    previous = Tana.app
    load File.join(EXAMPLES, "app.rb")
    transport = Tana::Testing.call(Tana.app, "GET", "/", [[":authority", "example.test"]])

    assert_equal [200, "hello from example.test\n"], [transport.status, transport.body]
    assert_equal 404, Tana::Testing.call(Tana.app, "GET", "/other").status
    assert_equal 8, Tana.config.max_threads
  ensure
    Tana.app = previous
    Tana.config.max_threads = threads
  end

  def test_rack_config
    app = Rack::Builder.parse_file(File.join(EXAMPLES, "config.ru"))
    app = app[0] if app.is_a?(Array)
    transport = Tana::Testing.call(Tana::Rack::Adapter.new(Rack::Lint.new(app)), "GET", "/", [[":authority", "example.test"]])

    assert_equal [200, "hello from example.test\n"], [transport.status, transport.body]
  end
end
