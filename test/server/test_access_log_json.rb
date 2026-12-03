require "test_helper"
require "json"
require "stringio"
require "tana/client"
require "tana/server"
require "tana/server/access_log"
require "tana/server/reactor"
require "tana/cli/command"

class TestAccessLogJSON < Minitest::Test
  def test_threaded_and_reactor_json_access_log_and_escaping
    app = lambda do |request, response|
      response.deliver("ok:#{request.path}")
    end

    [false, true].each do |use_reactor|
      io = StringIO.new
      config = Tana::Server::Config.new
      config.access_log = Tana::Server::AccessLog.new(io)
      config.access_log_format = :json
      config.access_log_query = true
      server = use_reactor ? Tana::Server::Reactor.new(app, config) : Tana::Server.new(app, config)
      port = server.listen_tcp("127.0.0.1", 0)
      server.start

      begin
        client = Tana::Client.tcp("127.0.0.1", port)
        client.start
        resp = client.request("GET", "/hello?q=\"a\\b\"")
        assert_equal 200, resp.status
        client.close
      ensure
        server.stop
        config.access_log.close
      end

      lines = io.string.lines
      assert_equal 1, lines.length
      parsed = JSON.parse(lines[0])
      assert_equal 1, parsed["connection"]
      assert_equal 1, parsed["stream"]
      assert_equal "127.0.0.1", parsed["address"]
      assert_equal "GET", parsed["method"]
      assert_equal "/hello?q=\"a\\b\"", parsed["target"]
      assert_equal 200, parsed["status"]
      assert_operator parsed["bytes"], :>, 0
      assert_kind_of Numeric, parsed["queue"]
      assert_kind_of Numeric, parsed["seconds"]
      assert_equal(-1, parsed["reset"])
    end
  end

  def test_access_log_build_accepts_json_symbol_and_cli_option
    io = StringIO.new
    logger, owned = Tana::Server::AccessLog.build(:json, default_io: io)
    assert owned
    assert_instance_of Tana::Server::AccessLog, logger
    logger.close

    opts = Tana::CLI::Command.parse(["--access-log-format", "json", "--access-log-no-query"])
    config = Tana::CLI::Command.configure_app(Tana::Server::Config.new, opts, nil)
    assert_equal :json, config.access_log_format
    assert_equal true, config.access_log
    assert_equal false, config.access_log_query
  end

  def test_json_access_log_escapes_invalid_utf8_and_preserves_valid_utf8
    app = ->(_request, response) { response.deliver("ok") }
    # The default external encoding of a C locale is US-ASCII.
    io = StringIO.new(+"")
    config = Tana::Server::Config.new
    config.access_log = Tana::Server::AccessLog.new(io)
    config.access_log_format = :json
    server = Tana::Server.new(app, config)
    port = server.listen_tcp("127.0.0.1", 0)
    server.start

    begin
      client = Tana::Client.tcp("127.0.0.1", port)
      client.start
      bad_target = "/bad/%FF/end"
      utf8_target = "/caf%C3%A9"
      assert_equal 200, client.request("GET", bad_target).status
      assert_equal 200, client.request("GET", utf8_target).status
      client.close
    ensure
      server.stop
      config.access_log.close
    end

    lines = io.string.lines
    assert_equal 2, lines.length
    lines.each do |line|
      assert_equal Encoding::UTF_8, line.encoding
      assert line.valid_encoding?, "expected valid UTF-8 JSON line: #{line.inspect}"
    end
    parsed_bad = JSON.parse(lines[0])
    assert_equal bad_target, parsed_bad["target"]
    parsed_utf8 = JSON.parse(lines[1])
    assert_equal utf8_target, parsed_utf8["target"]

    # Also verify 3-byte, 4-byte, and malformed UTF-8 directly in escape_json_string.
    helper = Object.new.extend(Tana::Server::RequestLog)
    [ ["/bad/\xff/end".b, "/bad/\u00ff/end"], ["/café".b, "/café"] ].each do |input, expected|
      assert_equal expected, JSON.parse(%("#{helper.send(:escape_json_string, input)}"))
    end
    escaped = helper.send(:escape_json_string, "棚🚀\xc3\xe0\x80\x80\xff".b)
    assert_equal Encoding::UTF_8, escaped.encoding
    assert escaped.valid_encoding?
    assert_equal "棚🚀\u00c3\u00e0\u0080\u0080\u00ff", JSON.parse("\"#{escaped}\"")
  end

  def test_access_log_query_false_strips_query_string_in_both_formats
    app = ->(_request, response) { response.deliver("ok") }

    [:logfmt, :json].each do |fmt|
      io = StringIO.new
      config = Tana::Server::Config.new
      config.access_log = Tana::Server::AccessLog.new(io)
      config.access_log_format = fmt
      config.access_log_query = false
      server = Tana::Server.new(app, config)
      port = server.listen_tcp("127.0.0.1", 0)
      server.start

      begin
        client = Tana::Client.tcp("127.0.0.1", port)
        client.start
        assert_equal 200, client.request("GET", "/reset?token=secret123").status
        client.close
      ensure
        server.stop
        config.access_log.close
      end

      line = io.string
      refute_includes line, "secret123"
      if fmt == :json
        assert_equal "/reset", JSON.parse(line)["target"]
      else
        assert_includes line, "GET /reset status=200"
      end
    end
  end

  def test_access_log_file_is_not_group_or_world_accessible
    require "tmpdir"
    Dir.mktmpdir("tana-log-mode") do |dir|
      log_path = File.join(dir, "access.log")
      old_umask = File.umask(0o022)
      logger = nil
      begin
        logger, _owned = Tana::Server::AccessLog.build(log_path)
      ensure
        File.umask(old_umask)
        logger&.close
      end
      mode = File.stat(log_path).mode & 0o777
      assert_equal 0, mode & 0o077, format("access log file mode %04o is group/world-accessible", mode)
    end
  end

  def test_access_log_survives_fork_in_worker_process
    require "tmpdir"
    Dir.mktmpdir("tana-fork-log") do |dir|
      path = File.join(dir, "access.log")
      io = File.open(path, "ab")
      logger = Tana::Server::AccessLog.new(io, close_io: true)
      begin
        pid = fork do
          logger.log("method=GET path=/forked status=200\n")
          logger.close
          exit!(0)
        end
        _, st = Process.waitpid2(pid)
        assert st.success?
      ensure
        logger.close
      end
      assert_includes File.read(path), "path=/forked", "AccessLog created before fork dropped all worker log lines"
    end
  end
end
