require "test_helper"
require "stringio"
require "rack/lint"
require "tana/rack"
require "tana/testing/transport"

# The Rack 3 adapter under Rack::Lint, over the transport in memory.
class TestRack < Minitest::Test
  include TanaTest

  def test_input_mixes_lines_reads_and_unread_across_chunks
    chunks = ["a\nbc\nd", "ef\ngh", "i"]
    body = Object.new
    body.define_singleton_method(:read) { chunks.shift }
    input = Tana::Rack::Input.new(body)
    assert_equal "a\n", input.gets
    assert_equal "bc\nd", input.unread
    assert_equal "", input.read(0)
    assert_equal "bc", input.read(2)
    assert_equal "\n", input.gets
    assert_equal "def\n", input.gets
    assert_equal "ghi", input.read(4)
    assert_nil input.gets
    assert_empty input.unread
  end

  def test_input_consumes_short_lines_without_shifting_the_tail_each_time
    chunks = ["a\n" * 1024 + "tail"]
    body = Object.new
    body.define_singleton_method(:read) { chunks.shift }
    input = Tana::Rack::Input.new(body)
    buffer = input.instance_variable_get(:@buffer)
    100.times { assert_equal "a\n", input.gets }
    assert_equal 2052, buffer.bytesize
    assert_equal "a\n" * 924 + "tail", input.read
  end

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

  def test_draining_is_a_live_check
    transport = Tana::Testing::Transport.new
    stopping = false
    transport.define_singleton_method(:draining?) { stopping }
    app = lambda do |env|
      draining = env.fetch("tana.draining")
      refute draining.call
      stopping = true
      assert draining.call
      [204, {}, []]
    end
    request = Tana::Testing.request(transport, "GET", "/")
    adapter = Tana::Rack::Adapter.new(Rack::Lint.new(app), errors: @errors)
    adapter.call(request, Tana::Response.new(transport, false))
    assert_equal 204, transport.status
  end

  def call(app, method, target, fields = [], body = nil, lint: true, **options)
    app = Rack::Lint.new(app) if lint
    adapter = Tana::Rack::Adapter.new(app, errors: @errors, **options)
    Tana::Testing.call(Native.new(adapter), method, target, fields, body)
  end

  def test_websocket_stream_under_lint
    fields = [[":protocol", "websocket"], ["sec-websocket-version", "13"]]
    ws = Tana::WebSocket
    peer_close = ws.append_masked("".b, ws::CLOSE, [1000].pack("n"), true, "mask")
    %i[close_read close_write].each do |method|
      app = lambda do |env|
        socket = env.fetch("tana.websocket").accept
        body = lambda do |stream|
          stream << "hello"
          stream.flush
          socket.write_binary("\xff".b)
          stream.public_send(method)
          assert_predicate stream, :closed?
          stream.close
        end
        [200, {}, body]
      end
      transport = call(app, "CONNECT", "/echo", fields, [peer_close])
      assert_equal "\x81\x05hello\x82\x01\xff\x88\x02\x03\xe8".b, transport.body
      assert_predicate transport, :ended?
    end
    assert_empty @errors.string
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
    assert_equal ["*/*", "a=1; b=2", nil], seen.values_at("HTTP_ACCEPT", "HTTP_COOKIE", "HTTP_X_FORWARDED_FOR")
    refute seen.key?("CONTENT_LENGTH")
    refute seen.key?("CONTENT_TYPE")
    refute seen.key?("rack.protocol")
    assert_equal [200, "hello"], [transport.status, transport.body]
    assert_equal [["content-type", "text/plain"], ["content-length", "5"]], transport.fields
    assert_predicate transport, :ended?
    assert_equal "", @errors.string
  end

  def test_repeated_fields_are_joined_in_wire_order
    seen = nil
    app = lambda do |env|
      seen = env
      [204, {}, []]
    end
    fields = [
      ["accept", "a"], ["x-tag", "1"], ["cookie", "a=1"], ["accept", "b"], ["x-tag", "2"],
      ["set-cookie", "c=1"], ["set-cookie", "d=2"], ["x-tag", ""], ["cookie", "b=2"], ["accept", "c"], ["cookie", "c=3"],
    ]
    call(app, "GET", "/", fields)

    assert_equal ["a, b, c", "1, 2, ", "a=1; b=2; c=3", "c=1"], seen.values_at("HTTP_ACCEPT", "HTTP_X_TAG", "HTTP_COOKIE", "HTTP_SET_COOKIE")
  end

  def test_forwarding_fields_are_omitted_for_known_and_custom_keys
    seen = nil
    app = lambda do |env|
      seen = env
      [200, {}, ["ok"]]
    end
    fields = [
      ["forwarded", "proto=https"], ["x-forwarded-for", "192.0.2.1"],
      ["x-forwarded-custom", "hidden"], ["client-ip", "198.51.100.77"], ["x-forwardedness", "visible"],
    ]
    call(app, "GET", "/", fields)
    refute seen.key?("HTTP_FORWARDED")
    refute seen.key?("HTTP_X_FORWARDED_FOR")
    refute seen.key?("HTTP_X_FORWARDED_CUSTOM")
    refute seen.key?("HTTP_CLIENT_IP")
    assert_equal "visible", seen["HTTP_X_FORWARDEDNESS"]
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
  def test_spool_limit_releases_space_after_rejection
    adapter = Tana::Rack::Adapter.new(->(_) { [204, {}, []] }, max_spool_bytes: 4)
    [["abc", "de"], ["abcd"]].zip([503, 204]).each do |chunks, status|
      transport = Tana::Testing::Transport.new(chunks)
      request = Tana::Testing.request(transport, "POST", "/upload")
      adapter.call(request, Tana::Response.new(transport, false))
      assert_equal status, transport.status
    end
  end

  def test_spool_limit_per_address
    statuses = {}
    adapter = nil
    send = lambda do |address, body|
      transport = Tana::Testing::Transport.new([body])
      request = Tana::Testing.request(transport, "POST", "/upload")
      request.remote_address = address
      adapter.call(request, Tana::Response.new(transport, false))
      transport.status
    end
    app = lambda do |env|
      if env["REMOTE_ADDR"] == "192.0.2.1" && statuses.empty?
        statuses[:same] = send.call("192.0.2.1", "ab")
        statuses[:other] = send.call("192.0.2.2", "ab")
      end
      [204, {}, []]
    end
    adapter = Tana::Rack::Adapter.new(app, max_spool_bytes: 8, max_spool_bytes_per_address: 4)
    assert_equal 204, send.call("192.0.2.1", "abc")
    assert_equal({ same: 503, other: 204 }, statuses)
  end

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
      "Proxy-Connection" => "close", "Rack.private" => nil,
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

  def test_field_validation_preserves_rack_newline_errors
    adapter = Tana::Rack::Adapter.new(nil)
    response = Tana::Response.new(nil, false)
    ["\r", "\n", "\r\n"].each do |newline|
      error = assert_raises(ArgumentError) do
        adapter.send(:write_head, {}, response, 200, { "set-cookie" => ["a=1", " b=2#{newline} "] })
      end
      assert_match(/newline/, error.message)
    end
    error = assert_raises(Tana::Error) do
      adapter.send(:write_head, {}, response, 200, { "x-test" => "a\0b" })
    end
    assert_equal "FIELDS-VALUE", error.rule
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

  def test_single_chunk_preserves_explicit_length_and_checks_duplicates
    app = ->(_) { [200, { "Content-Length" => " 3 ", "x-last" => "ok" }, ["abc"]] }
    transport = call(app, "GET", "/", lint: false)
    assert_equal [["content-length", "3"], ["x-last", "ok"]], transport.fields
    assert_equal "abc", transport.body

    app = ->(_) { [200, { "content-length" => ["3", "3"] }, ["abc"]] }
    assert_equal 500, call(app, "GET", "/", lint: false).status
  end

  def test_single_chunk_length_at_cache_boundary
    [255, 256].each do |size|
      body = "x" * size
      [{}, { "content-length" => size.to_s }].each do |headers|
        transport = call(->(_) { [200, headers, [body]] }, "GET", "/", lint: false)
        assert_equal size.to_s, transport["content-length"]
        assert_equal body, transport.body
      end
    end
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

  def test_extended_connect_omits_websocket_accept
    headers = {
      "rack.protocol" => "websocket",
      "sec-websocket-accept" => "from-app",
      "sec-websocket-protocol" => "chat",
    }
    app = ->(_) { [200, headers, ->(stream) { stream.close }] }
    fields = [[":protocol", "websocket"], ["sec-websocket-protocol", "chat"]]
    transport = call(app, "CONNECT", "/cable", fields, [], lint: false)

    assert_equal 200, transport.status
    assert_equal [["sec-websocket-protocol", "chat"]], transport.fields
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

  def test_protocol_lookup_is_limited_to_connect
    adapter = Tana::Rack::Adapter.new(->(_) { [403, {}, ["no"]] })
    %w[GET POST CONNECT].each do |method|
      transport = Tana::Testing::Transport.new
      fields = method == "CONNECT" ? [[":protocol", "websocket"]] : []
      request = Tana::Testing.request(transport, method, "/", fields)
      lookups = 0
      request.define_singleton_method(:protocol) do
        lookups += 1
        super()
      end
      adapter.call(request, Tana::Response.new(transport, false))
      assert_equal 403, transport.status
      assert_equal(method == "CONNECT" ? 1 : 0, lookups, method)
    end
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

  def test_error_in_body_close_is_passed_to_response_finished
    finished = []
    body = Object.new
    body.define_singleton_method(:each) { |&block| block.call("ok") }
    body.define_singleton_method(:close) { raise "close failure" }
    app = lambda do |env|
      env["rack.response_finished"] << ->(_env, status, _headers, error) { finished << [:first, status, error&.message] }
      env["rack.response_finished"] << ->(_env, status, _headers, error) { finished << [:second, status, error&.message] }
      [200, { "content-type" => "text/plain", "content-length" => "2" }, body]
    end

    transport = call(app, "GET", "/", lint: false)
    assert_equal [200, "ok"], [transport.status, transport.body]
    assert_predicate transport, :ended?
    assert_includes @errors.string, "close failure"
    assert_equal [[:second, 200, "close failure"], [:first, 200, "close failure"]], finished
  end

  def test_response_finished_keeps_body_error_when_close_also_fails
    finished = nil
    body = Object.new
    body.define_singleton_method(:each) do |&block|
      block.call("partial")
      raise "body failure"
    end
    body.define_singleton_method(:close) { raise "close failure" }
    app = lambda do |env|
      env["rack.response_finished"] << ->(_env, _status, _headers, error) { finished = error }
      [200, {}, body]
    end

    error = assert_raises(RuntimeError) { call(app, "GET", "/", lint: false) }
    assert_equal "body failure", error.message
    assert_same error, finished
    assert_includes @errors.string, "close failure"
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

  def test_input_gets_reads_a_long_body_without_a_newline_in_linear_time
    chunk = "x".b * 16_384
    left = 4000
    body = Object.new
    body.define_singleton_method(:read) { (left -= 1) >= 0 ? chunk : nil }
    input = Tana::Rack::Input.new(body)
    started = Process.clock_gettime(Process::CLOCK_PROCESS_CPUTIME_ID)
    line = input.gets
    seconds = Process.clock_gettime(Process::CLOCK_PROCESS_CPUTIME_ID) - started
    assert_equal 4000 * 16_384, line.bytesize
    assert_operator seconds, :<, 0.5
  end

  def test_input_gets_finds_newlines_after_multibyte_text
    chunks = ["caf\u00e9", "\u00e9t\u00e9\nx", "\n"]
    body = Object.new
    body.define_singleton_method(:read) { chunks.shift }
    input = Tana::Rack::Input.new(body)
    assert_equal "caf\u00e9\u00e9t\u00e9\n".b, input.gets.b
    assert_equal "x\n", input.gets
    assert_nil input.gets
  end

  def test_head_304_does_not_inject_zero_content_length
    transport = call(->(_env) { [304, { "etag" => '"v1"' }, [""]] }, "HEAD", "/asset.js", lint: false)
    assert_nil transport["content-length"], "Rack HEAD 304 injected Content-Length: 0"
  end

  def test_returns_4xx_for_malformed_websocket_client_headers
    errors = []
    adapter = Tana::Rack::Adapter.new(
      lambda do |env|
        ws = env["tana.websocket"].accept
        [200, {}, ->(_s) { ws.close }]
      end,
      errors: @errors,
    )
    adapter.on_error = ->(err, ctx) { errors << [err, ctx] }
    transport = Tana::Testing::Transport.new
    request = Tana::Testing.request(transport, "CONNECT", "/ws", [[":protocol", "websocket"], ["sec-websocket-version", "8"]])
    adapter.call(request, Tana::Response.new(transport, false))

    refute_equal 500, transport.status, "Rack::Adapter answered 500 for client Sec-WebSocket-Version: 8"
    assert_empty errors, "Rack::Adapter reported malformed client WebSocket header as an app error"
  end

  def test_closes_to_ary_body_only_once
    closes = 0
    body_obj = Object.new
    body_obj.define_singleton_method(:to_ary) do
      closes += 1
      ["hello"]
    end
    body_obj.define_singleton_method(:close) { closes += 1 }

    transport = call(->(_env) { [200, {}, body_obj] }, "GET", "/", lint: false)
    assert_equal 200, transport.status
    assert_equal 1, closes, "Rack::Adapter closed a to_ary body twice"
  end

  def test_early_hints_strips_connection_headers_and_trims_ows
    app = lambda do |env|
      env["rack.early_hints"].call({ "connection" => "close", "rack.custom" => "1", "link" => " </a.css>; rel=preload " })
      [200, {}, ["ok"]]
    end
    transport = call(app, "GET", "/", lint: false)
    assert_equal 200, transport.status
    assert_equal [[103, [["link", "</a.css>; rel=preload"]]]], transport.informational
  end
end
