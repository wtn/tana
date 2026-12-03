require "test_helper"
require "selenium-webdriver"
require_relative "origin"

class TestBrowsers < Minitest::Test
  BROWSERS = %w[chrome firefox safari_tp].freeze
  MODES = %w[threaded reactor].freeze
  SCRIPT = File.read(File.join(__dir__, "checks.js")).freeze

  def self.select_values(key, choices)
    values = ENV.fetch(key, choices.join(",")).split(",").map(&:strip).uniq
    raise ArgumentError, "#{key} takes #{choices.join(", ")}" if values.empty? || !(values - choices).empty?

    values
  end

  select_values("TANA_BROWSER", BROWSERS).product(select_values("TANA_MODE", MODES)).each do |browser, mode|
    %w[http https].each do |scheme|
      define_method("test_#{browser}_#{mode}_#{scheme}") do
        launch(browser)
        origin = BrowserOrigin.new(mode, scheme)
        begin
          @driver.navigate.to(origin.url)
          assert_equal "Tana browser tests", @driver.title
          result = @driver.execute_async_script(SCRIPT, origin.other)
          check(result, scheme)
          assert_equal ["OPTIONS", "GET", "GET"], origin.cors_requests
          assert origin.reused_connection?, "sequential fetches did not reuse a connection"
        ensure
          origin.stop
        end
      end
    end
  end

  def teardown
    @driver&.quit
  end

  def launch(browser)
    preview = browser == "safari_tp"
    Selenium::WebDriver::Safari.technology_preview! if preview
    type = preview ? :safari : browser.to_sym
    options = Selenium::WebDriver::Options.public_send(type)
    options.accept_insecure_certs = true
    if browser == "firefox"
      binary = File.expand_path("~/Applications/Firefox.app/Contents/MacOS/firefox")
      options.binary = binary if File.executable?(binary)
      options.add_argument("-headless")
    elsif browser == "chrome"
      options.add_argument("--headless")
    end
    @driver = Selenium::WebDriver.for(type, options: options)
    if preview && @driver.capabilities.browser_name != "Safari Technology Preview"
      raise "Expected Safari Technology Preview"
    end
    @driver.manage.timeouts.page_load = 15
    @driver.manage.timeouts.script_timeout = 25
    puts "#{name}: #{@driver.capabilities.browser_name} #{@driver.capabilities.browser_version}"
  end

  def check(result, scheme)
    assert_empty result.fetch("errors")
    version = scheme == "https" ? "HTTP/2" : "HTTP/1.1"
    %w[native rack].each do |app|
      data = result.fetch(app)
      assert_equal [version, scheme, "/#{app}/caf%C3%A9", "x=a%26b"], data.fetch("url"), app
      assert_equal ["café au lait", "a&b"], data.fetch("form"), app
      assert_equal ["résumé", "sample.bin", [0, 1, 255]], data.fetch("upload"), app
      assert_equal ["POST", "kept"], data.fetch("redirect"), app
      assert_equal ["GET", ""], data.fetch("seeOther"), app
      assert_equal ["yes", false], data.fetch("cookie"), app
      socket = data.fetch("socket")
      assert_equal ["tana", "é" * 128, 1000], socket.take(3), app
      assert_equal app == "native", socket.last.include?("permessage-deflate"), app
    end
    assert_equal ["first\nsecond", "7"], result.fetch("event")
    assert_equal [206, "bytes 2-4/10", "234", "nosniff"], result.fetch("range")
    assert_equal [304, ""], result.fetch("conditional")
    assert_equal "attachment", result.fetch("download").split(";").first
    assert_equal ["allowed", "blocked"], result.fetch("cors")
    assert_equal [120, true], result.fetch("stream")
    assert_equal ["café & tea", "one\r\ntwo"], result.fetch("submission")
    assert_equal "blocked", result.fetch("nosniff")
  end
end
