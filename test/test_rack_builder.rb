require "test_helper"
require "open3"
require "tmpdir"
require "rack/lint"
require "tana/rack"
require "tana/testing/transport"

class TestRackBuilder < Minitest::Test
  include TanaTest

  class TagMiddleware
    def initialize(app, prefix, header: "x-trace", &block)
      @app = app
      @prefix = prefix
      @header = header
      @suffix = block ? block.call : ""
    end

    def call(env)
      status, headers, body = @app.call(env)
      prev = headers[@header]
      val = "#{@prefix}#{@suffix}"
      headers = headers.merge(@header => prev ? "#{prev},#{val}" : val)
      [status, headers, body]
    end
  end

  def call_rack(app, target, host: "example.test", lint: true)
    wrapped = lint ? Rack::Lint.new(app) : app
    adapter = Tana::Rack::Adapter.new(wrapped)
    Tana::Testing.call(adapter, "GET", target, [[":authority", host]])
  end

  def test_use_run_warmup_and_freeze_app
    warmed = nil
    app = Tana::Rack::Builder.app do
      freeze_app
      use(TagMiddleware, "outer", header: "x-order") { "1" }
      use TagMiddleware, "inner", header: "x-order"
      warmup { |built| warmed = built }
      run(->(_env) { [200, { "content-type" => "text/plain" }, ["ok"]] })
    end

    assert_same app, warmed
    assert_predicate app, :frozen?

    res = call_rack(app, "/")
    assert_equal 200, res.status
    assert_equal "ok", res.body
    assert_equal "inner,outer1", res["x-order"]
  end

  def test_run_accepts_block_and_validates_arguments
    app = Tana::Rack::Builder.app do
      run { |env| [200, { "content-type" => "text/plain" }, [env["PATH_INFO"]]] }
    end
    assert_equal "/hi", call_rack(app, "/hi").body

    assert_raises(ArgumentError) do
      Tana::Rack::Builder.app do
        run(->(_) { [200, {}, []] }) { [200, {}, []] }
      end
    end

    assert_raises(RuntimeError) { Tana::Rack::Builder.new.to_app }
  end

  def test_map_longest_prefix_nested_middleware_and_env_restoration
    app = Tana::Rack::Builder.app do
      use TagMiddleware, "global"

      map "/api" do
        use TagMiddleware, "api"
        run ->(env) { [200, { "content-type" => "text/plain" }, ["api:#{env["SCRIPT_NAME"]}|#{env["PATH_INFO"]}"]] }
      end

      map "/api/v2" do
        map "/users" do
          run ->(env) { [200, { "content-type" => "text/plain" }, ["v2users:#{env["SCRIPT_NAME"]}|#{env["PATH_INFO"]}"]] }
        end
        run ->(env) { [200, { "content-type" => "text/plain" }, ["v2:#{env["SCRIPT_NAME"]}|#{env["PATH_INFO"]}"]] }
      end

      run ->(env) { [200, { "content-type" => "text/plain" }, ["root:#{env["SCRIPT_NAME"]}|#{env["PATH_INFO"]}"]] }
    end

    assert_equal "root:|/", call_rack(app, "/").body
    assert_equal "root:|/apiv2", call_rack(app, "/apiv2").body

    api = call_rack(app, "/api")
    assert_equal "api:/api|", api.body
    assert_equal "api,global", api["x-trace"]

    assert_equal "api:/api|/", call_rack(app, "/api/").body
    assert_equal "api:/api|//items", call_rack(app, "///api//items").body
    assert_equal "v2:/api/v2|/list", call_rack(app, "/api/v2/list").body
    assert_equal "v2users:/api/v2/users|/42", call_rack(app, "/api/v2/users/42").body

    env = { "SCRIPT_NAME" => "/mount", "PATH_INFO" => "/api/boom", "SERVER_NAME" => "example.test", "HTTP_HOST" => "example.test" }
    boom_map = Tana::Rack::URLMap.new("/api" => ->(_e) { raise "boom" })
    assert_raises(RuntimeError) { boom_map.call(env) }
    assert_equal ["/mount", "/api/boom"], env.values_at("SCRIPT_NAME", "PATH_INFO")
  end

  def test_urlmap_host_routing_404_and_invalid_path
    app = Tana::Rack::Builder.app do
      map "http://admin.example.test/panel" do
        run ->(env) { [200, { "content-type" => "text/plain" }, ["admin:#{env["SCRIPT_NAME"]}|#{env["PATH_INFO"]}"]] }
      end

      map "/public" do
        run ->(env) { [200, { "content-type" => "text/plain" }, ["public:#{env["PATH_INFO"]}"]] }
      end
    end

    assert_equal "admin:/panel|/u", call_rack(app, "/panel/u", host: "admin.example.test").body
    assert_equal 404, call_rack(app, "/panel/u", host: "other.example.test").status
    assert_equal "public:/ok", call_rack(app, "/public/ok", host: "other.example.test").body

    miss = call_rack(app, "/missing", host: "other.example.test")
    assert_equal [404, "pass"], [miss.status, miss["x-cascade"]]

    assert_raises(ArgumentError) { Tana::Rack::URLMap.new("relative" => ->(_) { [200, {}, []] }) }
    assert_raises(ArgumentError) { Tana::Rack::URLMap.new("http://admin.example.test" => ->(_) { [200, {}, []] }) }
  end

  def test_parse_file_strips_bom_and_end_and_resolves_toplevel_constants
    Dir.mktmpdir("tana-ru") do |dir|
      ru = File.join(dir, "config.ru")
      File.write(ru, "\uFEFF" + <<~RUBY)
        class ToplevelRuProbe
          MARKER = "__END__NOT_A_MARKER"
        end
        run lambda { |_env|
          [200, { "content-type" => "text/plain" }, ["\#{ToplevelRuProbe.name}:\#{ToplevelRuProbe::MARKER}:\#{defined?(Adapter).inspect}"]]
        }
        __END__
        this is not valid ruby syntax {{{
      RUBY

      app = Tana::Rack::Builder.parse_file(ru)
      res = call_rack(app, "/")
      assert_equal 'ToplevelRuProbe:__END__NOT_A_MARKER:nil', res.body

      bad = File.join(dir, "legacy.ru")
      File.write(bad, "#\\ -w -p 9292\nrun ->(_) { [200, {}, []] }\n")
      err = assert_raises(RuntimeError) { Tana::Rack::Builder.parse_file(bad) }
      assert_includes err.message, "first comment line is no longer supported"
    end
  ensure
    Object.send(:remove_const, :ToplevelRuProbe) if Object.const_defined?(:ToplevelRuProbe)
  end

  def test_end_section_after_multibyte_text
    script = "# caf\u00E9 \u65E5\u672C\nrun 1\n"
    ["__END__", "__END__\n{{{", "__END__\r\n{{{"].each do |section|
      assert_equal script, Tana::Rack::Builder.strip_end_section(script + section)
    end
    kept = "#{script}__END__X\n"
    assert_equal kept, Tana::Rack::Builder.strip_end_section(kept)
    assert_equal kept, Tana::Rack::Builder.strip_end_section("#{kept}__END__\n{{{")
  end

  def test_rackup_loads_config_ru_without_rack_gem
    lib = File.expand_path("../lib", __dir__)
    Dir.mktmpdir("tana-no-rack") do |dir|
      ru = File.join(dir, "config.ru")
      File.write(ru, <<~RUBY)
        class CustomHeader
          def initialize(app)
            @app = app
          end

          def call(env)
            status, headers, body = @app.call(env)
            [status, headers.merge("x-no-rack" => "true"), body]
          end
        end

        use CustomHeader
        map "/hello" do
          run ->(env) { [200, { "content-type" => "text/plain" }, ["hi \#{env["SCRIPT_NAME"]}|\#{env["PATH_INFO"]} rack=\#{defined?(::Rack).inspect}"]] }
        end
      RUBY

      script = <<~RUBY
        require "tana/cli/rackup"
        require "tana/testing/transport"
        adapter = Tana::CLI::Rackup.app(#{ru.dump}, false)
        abort "failed to build adapter" unless adapter
        rack_files = $LOADED_FEATURES.select { |f| !f.include?("/tana/") && (f.include?("/gems/rack-") || f.end_with?("/rack.rb")) }
        abort "unexpected rack files loaded: \#{rack_files.inspect}" unless rack_files.empty?
        res = Tana::Testing.call(adapter, "GET", "/hello/world", [[":authority", "example.test"]])
        puts "\#{res.status} \#{res["x-no-rack"]} \#{res.body}"
      RUBY

      # 1. With RubyGems disabled completely (rack gem does not exist).
      out, status = Open3.capture2e(
        { "GEM_HOME" => dir, "GEM_PATH" => dir, "RUBYOPT" => nil },
        RbConfig.ruby, "--disable-gems", "-I", lib, "-e", script,
      )
      assert_predicate status, :success?, out
      assert_equal "200 true hi /hello|/world rack=nil", out.strip

      # 2. With normal environment (rack gem installed, but never loaded because ::Rack is unused).
      out2, status2 = Open3.capture2e(RbConfig.ruby, "-I", lib, "-e", script)
      assert_predicate status2, :success?, out2
      assert_equal "200 true hi /hello|/world rack=\"constant\"", out2.strip
    end
  end
end
