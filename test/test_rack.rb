require "test_helper"
require "stringio"
require "rack/lint"
require "tana/rack"
require "tana/testing/transport"

# The Rack 3 adapter under Rack::Lint, over the transport in memory.
class TestRack < Minitest::Test
  include TanaTest

  # Sets the address a server would resolve, then calls the adapter.
  class Native
    def initialize(adapter)
      @adapter = adapter
    end

    def call(request, response)
      request.remote_address = "192.0.2.7"
      @adapter.call(request, response)
    end
  end

  def setup
    @errors = StringIO.new
  end

  def call(app, method, target, fields = [], body = nil, lint: true, **options)
    app = Rack::Lint.new(app) if lint
    adapter = Tana::Rack::Adapter.new(app, errors: @errors, **options)
    Tana::Testing.call(Native.new(adapter), method, target, fields, body)
  end

  def test_env_of_a_get
    seen = nil
    app = lambda do |env|
      seen = env
      [200, { "content-type" => "text/plain" }, ["hello"]]
    end
    fields = [[":authority", "example.com:8080"], [":scheme", "https"], ["accept", "*/*"], ["cookie", "a=1"], ["cookie", "b=2"],
              ["x-forwarded-for", "192.0.2.1"], ["x-forwarded-for", "198.51.100.2"]]
    transport = call(app, "GET", "/a/b?c=1", fields)

    assert_equal "GET", seen["REQUEST_METHOD"]
    assert_equal ["", "/a/b", "c=1", "/a/b?c=1"], seen.values_at("SCRIPT_NAME", "PATH_INFO", "QUERY_STRING", "REQUEST_URI")
    assert_equal ["example.com", "8080", "example.com:8080"], seen.values_at("SERVER_NAME", "SERVER_PORT", "HTTP_HOST")
    assert_equal ["HTTP/2", "http", "192.0.2.7"], seen.values_at("SERVER_PROTOCOL", "rack.url_scheme", "REMOTE_ADDR")
    assert_equal ["*/*", "a=1; b=2", "192.0.2.1, 198.51.100.2"], seen.values_at("HTTP_ACCEPT", "HTTP_COOKIE", "HTTP_X_FORWARDED_FOR")
    refute seen.key?("CONTENT_LENGTH")
    refute seen.key?("CONTENT_TYPE")
    refute seen.key?("rack.protocol")
    assert_equal [200, "hello"], [transport.status, transport.body]
    assert_equal [["content-type", "text/plain"], ["content-length", "5"]], transport.fields
    assert_predicate transport, :ended?
    assert_equal "", @errors.string
  end

  def test_authority_forms
    seen = nil
    app = lambda do |env|
      seen = env
      [204, {}, []]
    end
    call(app, "GET", "/", [[":authority", "example.com"]])

    assert_equal ["example.com", nil, "example.com"], seen.values_at("SERVER_NAME", "SERVER_PORT", "HTTP_HOST")
    call(app, "GET", "/", [[":authority", "[2001:db8::1]:8443"]])

    assert_equal ["[2001:db8::1]", "8443"], seen.values_at("SERVER_NAME", "SERVER_PORT")
    call(app, "GET", "/", [[":authority", "[::1]"]])

    assert_equal ["[::1]", nil], seen.values_at("SERVER_NAME", "SERVER_PORT")
  end

  def test_content_headers_are_cgi_variables
    seen = nil
    app = lambda do |env|
      seen = env
      [200, {}, [env["rack.input"].read]]
    end
    transport = call(app, "POST", "/upload", [["content-type", "application/json"], ["content-length", "13"]], ['{"a":', '"hello"}'])

    assert_equal ["application/json", "13"], seen.values_at("CONTENT_TYPE", "CONTENT_LENGTH")
    refute seen.key?("HTTP_CONTENT_TYPE")
    refute seen.key?("HTTP_CONTENT_LENGTH")
    assert_equal '{"a":"hello"}', transport.body
  end

  # A body that ended within the memory buffer of the server and had
  # no content-length field: the length is the bytes received.
  def test_content_length_from_a_buffered_body
    seen = nil
    app = lambda do |env|
      seen = env["CONTENT_LENGTH"]
      [200, {}, [env["rack.input"].read]]
    end
    transport = Tana::Testing::Transport.new(["abc", "de"])
    request = Tana::Request.new(Tana::Testing.request(transport, "POST", "/").fields, Tana::Body.new(transport, 5))
    Tana::Rack::Adapter.new(Rack::Lint.new(app), errors: @errors).call(request, Tana::Response.new(transport, false))

    assert_equal "5", seen
    assert_equal "abcde", transport.body
  end

  # A body of unknown length is read to a Tempfile, so the app gets
  # CONTENT_LENGTH and a rack.input it can read as a whole.
  def test_body_of_unknown_length_is_spilled
    seen = nil
    path = nil
    app = lambda do |env|
      seen = env["CONTENT_LENGTH"]
      path = env["rack.input"].path
      [200, {}, [env["rack.input"].read(4), "|", env["rack.input"].read]]
    end
    transport = call(app, "POST", "/upload", [], ["abc", "defg", "h"], lint: false)

    assert_equal "8", seen
    assert_equal "abcd|efgh", transport.body
    refute File.exist?(path)
  end

  # The server ends a body above its limit, and the read raises.
  def test_spill_file_is_removed_when_the_body_is_cut
    transport = Tana::Testing::Transport.new(["abc"])
    request = Tana::Testing.request(transport, "POST", "/upload")
    transport.cancel
    before = Dir.glob(File.join(Dir.tmpdir, "tana-rack-input*")).length
    adapter = Tana::Rack::Adapter.new(->(_) { [200, {}, []] }, errors: @errors)

    assert_rule("STREAM-CANCELLED") { adapter.call(request, Tana::Response.new(transport, false)) }
    assert_equal before, Dir.glob(File.join(Dir.tmpdir, "tana-rack-input*")).length
  end

  # rack.url_scheme is the scheme of the last hop, and :scheme is what
  # the proxy sent for the hop of the client.
  def test_url_scheme_is_the_scheme_of_the_listener
    seen = nil
    app = lambda do |env|
      seen = env["rack.url_scheme"]
      [204, {}, []]
    end
    call(app, "GET", "/", [[":scheme", "https"]])

    assert_equal "http", seen
    transport = Tana::Testing::Transport.new([])
    request = Tana::Testing.request(transport, "GET", "/")
    request.hop_scheme = "https"
    Tana::Rack::Adapter.new(Rack::Lint.new(app), errors: @errors).call(request, Tana::Response.new(transport, false))

    assert_equal "https", seen
  end

  def test_error_before_the_head_goes_to_the_error_hook
    seen = []
    transport = Tana::Testing::Transport.new([])
    adapter = Tana::Rack::Adapter.new(->(_) { raise "app failure" }, errors: @errors)
    adapter.on_error = ->(error, context) { seen << [error.message, context] }
    adapter.call(Tana::Testing.request(transport, "GET", "/"), Tana::Response.new(transport, false))

    assert_equal 500, transport.status
    assert_equal [["app failure", "rack app"]], seen
    assert_includes @errors.string, "app failure"
  end

  def test_rack_input
    lines = nil
    app = lambda do |env|
      input = env["rack.input"]
      first = input.gets
      buffer = +"old"
      input.read(3, buffer)
      rest = []
      input.each { |line| rest << line }
      lines = [first, buffer, rest, input.read(1), input.read, input.gets]
      [200, {}, []]
    end
    call(app, "POST", "/", [["content-length", "17"]], ["one\ntw", "o\nthree\nfou", "r"])

    assert_equal ["one\n", "two", ["\n", "three\n", "four"], nil, "", nil], lines
    assert_equal Encoding::BINARY, lines[0].encoding
  end

  def test_head_set_cookie_and_dropped_fields
    headers = {
      "content-type" => "text/plain", "content-length" => "5", "set-cookie" => ["a=1", "b=2"], "connection" => "close",
      "keep-alive" => "timeout=5", "transfer-encoding" => "chunked", "upgrade" => "h2c", "rack.hijack" => nil,
    }
    app = ->(_) { [200, headers.reject { |name, _| name == "rack.hijack" }, []] }
    transport = call(app, "HEAD", "/", lint: false)

    assert_equal [["content-type", "text/plain"], ["content-length", "5"], ["set-cookie", "a=1"], ["set-cookie", "b=2"]], transport.fields
    assert_equal "", transport.body
    assert_predicate transport, :ended?
  end

  def test_header_names_of_the_app_go_out_in_lowercase
    headers = { "Content-Type" => "text/plain", "Set-Cookie" => ["a=1", "b=2"], "Connection" => "close", "Keep-Alive" => "timeout=5" }
    transport = call(->(_) { [200, headers, ["ok"]] }, "GET", "/", lint: false)

    assert_equal 200, transport.status
    assert_equal [["content-type", "text/plain"], ["set-cookie", "a=1"], ["set-cookie", "b=2"], ["content-length", "2"]], transport.fields
  end

  def test_optional_whitespace_at_field_edges
    transport = call(->(_) { [200, { "x-test" => " \t a b \t" }, ["ok"]] }, "GET", "/")
    assert_equal 200, transport.status
    assert_equal "a b", transport["x-test"]
  end

  def test_enumerable_body_and_close
    closed = 0
    body = Object.new
    body.define_singleton_method(:each) { |&block| ["one ", "two"].each(&block) }
    body.define_singleton_method(:close) { closed += 1 }
    transport = call(->(_) { [200, { "content-type" => "text/plain" }, body] }, "GET", "/")

    assert_equal "one two", transport.body
    assert_equal [4, 3], transport.writes
    assert_equal 1, closed
    assert_nil transport["content-length"]
  end

  def test_body_with_to_path
    file = Tempfile.new("tana-rack-test")
    file.write("file content")
    file.close
    body = Object.new
    body.define_singleton_method(:each) { |&block| block.call("from each") }
    body.define_singleton_method(:to_path) { file.path }
    transport = call(->(_) { [200, {}, body] }, "GET", "/", lint: false)

    assert_equal "file content", transport.body
  ensure
    file&.close!
  end

  def test_content_length_of_the_app_is_checked
    app = ->(_) { [200, { "content-length" => "10" }, ["short"]] }
    assert_rule("RESPONSE-CONTENT-LENGTH") { call(app, "GET", "/", lint: false) }
  end

  def test_streaming_body_early_hints_and_response_finished
    order = []
    app = lambda do |env|
      env["rack.early_hints"].call("link" => "</a.css>; rel=preload")
      env["rack.response_finished"] << ->(_env, status, _headers, error) { order << [:first, status, error] }
      env["rack.response_finished"] << ->(_env, status, _headers, error) { order << [:second, status, error] }
      body = lambda do |stream|
        stream.write("one ")
        order << :written
        stream << "two"
        stream.close
      end
      [200, { "content-type" => "text/plain" }, body]
    end
    transport = call(app, "GET", "/stream")

    assert_equal [[103, [["link", "</a.css>; rel=preload"]]]], transport.informational
    assert_equal "one two", transport.body
    assert_equal [4, 3], transport.writes
    assert_equal [:written, [:second, 200, nil], [:first, 200, nil]], order
    assert_predicate transport, :ended?
  end

  def test_streaming_body_is_called_after_the_head
    transport = Tana::Testing::Transport.new([])
    status_at_call = nil
    body = lambda do |stream|
      status_at_call = transport.status
      stream.close
    end
    adapter = Tana::Rack::Adapter.new(->(_) { [200, { "content-type" => "text/event-stream" }, body] }, errors: @errors)
    adapter.call(Tana::Testing.request(transport, "GET", "/events"), Tana::Response.new(transport, false))

    assert_equal 200, status_at_call
    assert_equal [["content-type", "text/event-stream"]], transport.fields
    assert_equal "", transport.body
    assert_predicate transport, :ended?
  end

  def test_streaming_body_reads_the_request
    app = lambda do |_env|
      body = lambda do |stream|
        while (chunk = stream.read(3))
          stream.write(chunk.upcase)
        end
        stream.close
      end
      [200, {}, body]
    end
    transport = call(app, "POST", "/", [["content-length", "7"]], ["abcd", "efg"])

    assert_equal "ABCDEFG", transport.body
  end

  # Extended CONNECT (RFC 8441): rack.protocol in the env, and the
  # rack.protocol response header accepts the request.
  def test_extended_connect_as_rack_protocol
    seen = nil
    app = lambda do |env|
      seen = env.values_at("rack.protocol", "CONTENT_LENGTH", "PATH_INFO")
      body = lambda do |stream|
        stream.write(stream.read(5).reverse)
        stream.close
      end
      [101, { "rack.protocol" => "websocket" }, body]
    end
    transport = call(app, "CONNECT", "/cable", [[":protocol", "websocket"]], ["hello"], lint: false)

    assert_equal [["websocket"], nil, "/cable"], seen
    assert_equal 200, transport.status
    assert_equal "olleh", transport.body
    assert_equal [], transport.fields
  end

  # A 2xx to CONNECT is an accepted tunnel (RFC 8441). An app that
  # answers 2xx with no rack.protocol header accepted none.
  def test_extended_connect_that_the_app_does_not_accept_is_a_501
    closed = 0
    seen = []
    body = Object.new
    body.define_singleton_method(:each) { |&block| block.call("ordinary response") }
    body.define_singleton_method(:close) { closed += 1 }
    transport = Tana::Testing::Transport.new([])
    request = Tana::Testing.request(transport, "CONNECT", "/cable", [[":protocol", "websocket"]])
    adapter = Tana::Rack::Adapter.new(->(_) { [200, { "content-type" => "text/plain" }, body] }, errors: @errors)
    adapter.on_error = ->(error, context) { seen << [error.rule, context] }
    adapter.call(request, Tana::Response.new(transport, false))

    assert_equal [501, ""], [transport.status, transport.body]
    assert_predicate transport, :ended?
    assert_equal 1, closed
    assert_equal [["RACK-CONNECT-UNACCEPTED", "rack app"]], seen
  end

  # An app that reads rack.input of an extended CONNECT request does
  # not wait for the tunnel: the input is empty.
  def test_rack_input_of_an_extended_connect_is_empty
    seen = nil
    app = lambda do |env|
      seen = env["rack.input"].read
      [200, {}, []]
    end
    transport = call(app, "CONNECT", "/cable", [[":protocol", "websocket"]], ["tunnel bytes"], lint: false)

    assert_equal "", seen
    assert_equal 501, transport.status
  end

  def test_extended_connect_refused_by_the_app_goes_out_as_written
    app = ->(_) { [403, { "content-type" => "text/plain" }, ["no"]] }
    transport = call(app, "CONNECT", "/cable", [[":protocol", "websocket"]], [], lint: false)

    assert_equal [403, "no"], [transport.status, transport.body]
  end

  def test_rack_protocol_that_the_request_did_not_offer
    app = ->(_) { [200, { "rack.protocol" => "other" }, []] }
    transport = call(app, "CONNECT", "/cable", [[":protocol", "websocket"]], [], lint: false)

    assert_equal 500, transport.status
    assert_includes @errors.string, "rack.protocol"
  end

  def test_app_error_before_the_head_is_a_500
    closed = false
    finished = nil
    app = lambda do |env|
      env["rack.response_finished"] << ->(_env, status, _headers, error) { finished = [status, error.class] }
      raise "app failure"
    end
    transport = call(app, "GET", "/", lint: false)

    assert_equal 500, transport.status
    assert_equal "", transport.body
    assert_includes @errors.string, "RuntimeError: app failure"
    assert_equal [0, RuntimeError], finished
    refute closed
  end

  def test_error_in_the_body_after_the_head
    closed = 0
    finished = nil
    body = Object.new
    body.define_singleton_method(:each) do |&block|
      block.call("partial")
      raise "body failure"
    end
    body.define_singleton_method(:close) { closed += 1 }
    app = lambda do |env|
      env["rack.response_finished"] << ->(_env, status, _headers, error) { finished = [status, error.message] }
      [200, {}, body]
    end

    error = assert_raises(RuntimeError) { call(app, "GET", "/", lint: false) }
    assert_equal "body failure", error.message
    assert_equal 1, closed
    assert_equal [200, "body failure"], finished
    assert_includes @errors.string, "body failure"
  end

  def test_invalid_responses_return_500_without_leaking_headers
    bad_cases = [
      ["bare CR in value", [200, { "x-leak" => "secret", "x-test" => "a\rx-inj: 1" }, ["ok"]]],
      ["bare LF in value", [200, { "x-leak" => "secret", "x-test" => "a\nx-inj: 1" }, ["ok"]]],
      ["CRLF in value", [200, { "x-leak" => "secret", "x-test" => "a\r\nx-inj: 1" }, ["ok"]]],
      ["NUL in value", [200, { "x-leak" => "secret", "x-test" => "a\x00b" }, ["ok"]]],
      ["C0 control in value", [200, { "x-leak" => "secret", "x-test" => "a\x01b" }, ["ok"]]],
      ["DEL in value", [200, { "x-leak" => "secret", "x-test" => "a\x7fb" }, ["ok"]]],
      ["space in name", [200, { "x-leak" => "secret", "x test" => "a" }, ["ok"]]],
      ["colon in name", [200, { "x-leak" => "secret", "x-test:x-inj" => "a" }, ["ok"]]],
      ["CRLF in name", [200, { "x-leak" => "secret", "x-test\r\nx-inj" => "a" }, ["ok"]]],
      ["status 0", [0, { "x-leak" => "secret" }, ["ok"]]],
      ["status 99", [99, { "x-leak" => "secret" }, ["ok"]]],
      ["status 600", [600, { "x-leak" => "secret" }, ["ok"]]],
    ]

    bad_cases.each do |label, tuple|
      errors = StringIO.new
      hooked = []
      adapter = Tana::Rack::Adapter.new(->(_) { tuple }, errors: errors)
      adapter.on_error = ->(err, ctx) { hooked << [err.class, ctx] }
      transport = Tana::Testing::Transport.new([])
      adapter.call(Tana::Testing.request(transport, "GET", "/"), Tana::Response.new(transport, false))

      assert_equal 500, transport.status, "#{label}: expected 500"
      assert_equal "", transport.body, "#{label}: expected empty body"
      assert_nil transport["x-leak"], "#{label}: prior headers must not leak onto 500"
      refute_empty errors.string, "#{label}: expected rack.errors output"
      assert_equal 1, hooked.length, "#{label}: expected on_error hook"
    end
  end

  def test_cancelled_request_closes_the_body
    closed = 0
    finished = nil
    transport = Tana::Testing::Transport.new([])
    body = Object.new
    body.define_singleton_method(:each) do |&block|
      block.call("one")
      transport.cancel
      block.call("two")
    end
    body.define_singleton_method(:close) { closed += 1 }
    app = lambda do |env|
      env["rack.response_finished"] << ->(_env, _status, _headers, error) { finished = error.class }
      [200, {}, body]
    end
    request = Tana::Testing.request(transport, "GET", "/")
    adapter = Tana::Rack::Adapter.new(app, errors: @errors)

    assert_rule("STREAM-CANCELLED") { adapter.call(request, Tana::Response.new(transport, false)) }
    assert_equal 1, closed
    assert_equal Tana::Error, finished
    assert_equal "", @errors.string
  end

  def test_request_with_no_authority_uses_the_server_name
    seen = nil
    app = lambda do |env|
      seen = env
      [200, {}, []]
    end
    transport = Tana::Testing::Transport.new([])
    block = Tana::HTTP2::HPACK::Block.new
    [[":method", "GET"], [":scheme", "http"], [":path", "/"]].each { |name, value| block.add_strings(name, value) }
    request = Tana::Request.new(Tana::Fields.new(block), Tana::Body.new(transport, 0))
    Tana::Rack::Adapter.new(Rack::Lint.new(app), errors: @errors, server_name: "app.internal").call(request, Tana::Response.new(transport, false))

    assert_equal "app.internal", seen["SERVER_NAME"]
    refute seen.key?("HTTP_HOST")
    refute seen.key?("REMOTE_ADDR")
  end
end
