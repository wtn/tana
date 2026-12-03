require "support/server_helper"
require "stringio"
require "rack/lint"
require "tana/rack"
require "tana/server/reactor"

# A Rack app under Rack::Lint behind a Tana::Server, with the HTTP/2
# test client.
class TestServerRack < Minitest::Test
  include ServerTest

  APP = lambda do |env|
    case env["PATH_INFO"]
    when "/env"
      keys = %w[REQUEST_METHOD SCRIPT_NAME PATH_INFO QUERY_STRING SERVER_NAME SERVER_PORT SERVER_PROTOCOL HTTP_HOST rack.url_scheme
                CONTENT_TYPE CONTENT_LENGTH HTTP_COOKIE HTTP_X_UNDER REMOTE_ADDR REQUEST_URI]
      [200, { "content-type" => "text/plain" }, [keys.map { |key| "#{key}=#{env[key]}" }.join("\n")]]
    when "/echo"
      [200, { "content-type" => "application/octet-stream" }, [env["rack.input"].read]]
    when "/length"
      input = env["rack.input"]
      size = 0
      while (chunk = input.read(65_536))
        size += chunk.bytesize
      end
      [200, { "content-type" => "text/plain" }, ["#{env["CONTENT_LENGTH"]} #{size} #{input.class.name}"]]
    when "/stream"
      body = lambda do |stream|
        3.times { |i| stream.write("chunk #{i}\n") }
        stream.close
      end
      [200, { "content-type" => "text/plain" }, body]
    when "/empty"
      [204, {}, []]
    when "/raise"
      raise "rack app failure"
    when "/raise-late"
      body = Enumerator.new do |out|
        out << "partial"
        raise "rack body failure"
      end
      [200, { "content-type" => "text/plain" }, body]
    when "/hints"
      env["rack.early_hints"].call("link" => "</a.css>; rel=preload")
      [200, { "content-type" => "text/plain" }, ["hinted"]]
    else
      [404, { "content-type" => "text/plain" }, ["not found"]]
    end
  end

  def start_rack(&block)
    @rack_errors = StringIO.new
    adapter = Tana::Rack::Adapter.new(Rack::Lint.new(APP), errors: @rack_errors)
    start_server(adapter, &block)
    server = @server
    adapter.on_error = ->(error, context) { server.error(error, context) }
  end

  def test_env
    start_rack
    fields = [[":authority", "example.com:8080"], ["cookie", "a=1"], ["cookie", "b=2"], ["content-type", "text/plain"], ["content-length", "2"]]
    response = client.request("POST", "/env?x=1&y=%20", fields, "hi")
    env = response.body.lines(chomp: true).to_h { |line| line.split("=", 2) }

    assert_equal 200, response.status
    assert_equal ["POST", "", "/env", "x=1&y=%20", "/env?x=1&y=%20"], env.values_at("REQUEST_METHOD", "SCRIPT_NAME", "PATH_INFO", "QUERY_STRING", "REQUEST_URI")
    assert_equal ["example.com", "8080", "example.com:8080", "HTTP/2", "http"], env.values_at("SERVER_NAME", "SERVER_PORT", "HTTP_HOST", "SERVER_PROTOCOL", "rack.url_scheme")
    assert_equal ["text/plain", "2", "a=1; b=2"], env.values_at("CONTENT_TYPE", "CONTENT_LENGTH", "HTTP_COOKIE")
    assert_equal "", @rack_errors.string
  end

  def test_body_within_the_buffer
    start_rack
    body = "b" * 300_000
    response = client.request("POST", "/echo", [["content-length", body.bytesize.to_s]], body)

    assert_equal body, response.body
    assert_equal "300000 300000 Rack::Lint::Wrapper::InputWrapper", client.request("POST", "/length", [], body).body
  end

  def test_large_bodies
    start_rack
    body = "u" * 3_000_000

    assert_equal "3000000 3000000 Rack::Lint::Wrapper::InputWrapper", client.request("POST", "/length", [["content-length", "3000000"]], body).body
    assert_equal "3000000 3000000 Rack::Lint::Wrapper::InputWrapper", client.request("POST", "/length", [], body).body
    # The app thread removes the file after the response.
    50.times { break if Dir.glob(File.join(Dir.tmpdir, "tana-rack-input*")).empty?; sleep(0.02) }
    assert_empty Dir.glob(File.join(Dir.tmpdir, "tana-rack-input*"))
  end

  def test_spool_budget_is_available_after_refusal
    adapter = Tana::Rack::Adapter.new(APP, max_spool_bytes: 32_768)
    start_server(adapter) do |config|
      config.max_threads = 1
      config.body_buffer_limit = 1024
      config.stream_request_bodies = true
      config.initial_window_size = 16_384
    end
    adapter.on_event = ->(name) { @server.counters.count(name) }
    one = client
    assert_equal 503, one.request("POST", "/echo", [], "x" * 32_769).status
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 2
    sleep 0.01 while @server.pool.busy > 0 && Process.clock_gettime(Process::CLOCK_MONOTONIC) < deadline
    payload = "y" * 32_768
    response = one.request("POST", "/echo", [], payload)
    assert_equal 200, response.status, response.reset_code.inspect
    assert_equal payload.bytesize, response.body.bytesize
    assert_equal 1, @server.counters.event("limit.rack_spool")
  end

  def test_body_with_no_content_length_above_the_limit_is_a_413
    start_rack { |config| config.max_body_size = 2_000_000 }
    response = client.request("POST", "/length", [], "u" * 3_000_000)

    assert_equal [413, "LIMIT-BODY"], [response.status, response.body]
    assert_equal 1, @server.counters.event("limit.body")
    # The app thread removes the file when its read of the body raises.
    50.times { break if Dir.glob(File.join(Dir.tmpdir, "tana-rack-input*")).empty?; sleep(0.02) }
    assert_empty Dir.glob(File.join(Dir.tmpdir, "tana-rack-input*"))
  end

  def test_streaming_head_and_no_content
    start_rack
    connection = client

    assert_equal "chunk 0\nchunk 1\nchunk 2\n", connection.request("GET", "/stream").body
    head = connection.request("HEAD", "/echo")
    assert_equal [200, ""], [head.status, head.body]
    empty = connection.request("GET", "/empty")
    assert_equal [204, ""], [empty.status, empty.body]
    assert_nil empty.fields["content-length"]
    assert_equal [404, "not found"], connection.request("GET", "/missing").then { |response| [response.status, response.body] }
    assert_equal "", @rack_errors.string
  end

  def test_app_errors
    start_rack
    connection = client
    response = connection.request("GET", "/raise")

    assert_equal [500, ""], [response.status, response.body]
    assert_includes @rack_errors.string, "rack app failure"
    assert_equal "rack app: rack app failure", @errors.pop
    late = connection.request("GET", "/raise-late")

    assert_equal Frame::INTERNAL_ERROR, late.reset_code
    assert_includes @rack_errors.string, "rack body failure"
    assert_equal 404, connection.request("GET", "/missing").status
  end

  # A request field with an underscore would collide with a hyphen in
  # the env; the engine refuses the request.
  def test_underscore_in_a_field_name_does_not_reach_the_env
    start_rack
    response = client.request("GET", "/env", [["x_under", "1"]])

    assert_equal 400, response.status
  end

  # Extended CONNECT with a Rack streaming body must send the 200 head
  # before calling body.call(stream), or reading first would deadlock.
  def test_extended_connect_streaming_body_sends_head_before_reading
    app = lambda do |_env|
      body = lambda do |stream|
        data = stream.read(5)
        stream.write(data.reverse) if data
        stream.close
      end
      [101, { "rack.protocol" => "websocket" }, body]
    end
    @rack_errors = StringIO.new
    start_server(Tana::Rack::Adapter.new(app, errors: @rack_errors))
    one = client

    headers = [[":method", "CONNECT"], [":scheme", "http"], [":authority", "example.test"], [":path", "/ws"], [":protocol", "websocket"]]
    one.send_headers(1, headers, false)
    response = Tana::Client::Response.new
    until response.status > 0
      refute one.send(:read_stream_frame, 1, response)
    end
    assert_equal 200, response.status

    one.send_data(1, "hello", true)
    one.send(:read_response, 1, response)
    assert_equal "olleh", response.body
    assert_equal "", @rack_errors.string
  end

  def test_server_port_falls_back_to_tcp_listener_port_and_omits_on_unix
    app = Rack::Lint.new(lambda do |env|
      port = env.key?("SERVER_PORT") ? env["SERVER_PORT"] : "absent"
      [200, { "content-type" => "text/plain" }, ["#{env["SERVER_NAME"]}|#{port}|#{env["HTTP_HOST"]}"]]
    end)
    adapter = Tana::Rack::Adapter.new(app, errors: StringIO.new)
    start_server(adapter)

    unix_client = client
    assert_equal "example.com|absent|example.com", unix_client.request("GET", "/", [[":authority", "example.com"]]).body
    assert_equal "[::1]|absent|[::1]", unix_client.request("GET", "/", [[":authority", "[::1]"]]).body
    assert_equal "example.com|8080|example.com:8080", unix_client.request("GET", "/", [[":authority", "example.com:8080"]]).body

    [Tana::Server, Tana::Server::Reactor].each do |mode|
      tcp_server = mode.new(adapter, Tana::Server::Config.new)
      tcp_port = tcp_server.listen_tcp("127.0.0.1", 0)
      tcp_server.start
      tcp_client = Tana::Client.new(TCPSocket.new("127.0.0.1", tcp_port))
      tcp_client.start
      begin
        assert_equal "example.com|#{tcp_port}|example.com", tcp_client.request("GET", "/", [[":authority", "example.com"]]).body
        assert_equal "[::1]|#{tcp_port}|[::1]", tcp_client.request("GET", "/", [[":authority", "[::1]"]]).body
        assert_equal "example.com|8080|example.com:8080", tcp_client.request("GET", "/", [[":authority", "example.com:8080"]]).body
      ensure
        tcp_client.close rescue nil
        tcp_server.stop(1.0)
      end
    end
  end
end
