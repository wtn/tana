require "test_helper"
require "tana/testing/transport"

class TestResponse < Minitest::Test
  include TanaTest

  def call(method = "GET", fields = [], body = nil, &block)
    app = Object.new
    app.define_singleton_method(:call) { |request, response| block.call(request, response) }
    Tana::Testing.call(app, method, "/", fields, body)
  end

  def test_write_and_finish
    transport = call do |_, response|
      response.status = 201
      response["content-type"] = "text/plain"
      refute response.head_sent?
      response.write("hello ")
      assert response.head_sent?
      response.write("world")
      response.write("")
      refute response.finished?
      response.finish
      assert response.finished?
      assert_equal 11, response.written
    end

    assert_equal 201, transport.status
    assert_equal [["content-type", "text/plain"]], transport.fields
    assert_equal "hello world", transport.body
    assert_equal [6, 5], transport.writes
    assert transport.ended?
  end

  def test_deliver_sets_content_length
    transport = call do |_, response|
      response["content-type"] = "application/json"
      response.deliver('{"a":1}')
      assert response.finished?
    end

    assert_equal 200, transport.status
    assert_equal "7", transport["content-length"]
    assert_equal '{"a":1}', transport.body
    assert_equal [7], transport.writes
    assert transport.ended?
  end

  def test_deliver_of_an_empty_body_ends_with_the_head
    transport = call { |_, response| response.deliver("") }

    assert_equal "0", transport["content-length"]
    assert_empty transport.writes
    assert transport.ended?
  end

  def test_finish_alone_sends_a_head_that_ends_the_response
    transport = call do |_, response|
      response.status = 404
      response.finish
      response.finish
    end

    assert_equal 404, transport.status
    assert_equal "", transport.body
    assert transport.ended?
  end

  # RFC 9110 9.3.2 and 6.4.1
  def test_no_body_for_head_204_and_304
    transport = call("HEAD") do |_, response|
      response["content-length"] = "1234"
      response.write("ignored")
      response.finish
    end
    assert_equal ["1234", ""], [transport["content-length"], transport.body]
    assert transport.ended?

    transport = call("HEAD") { |_, response| response.deliver("hello") }
    assert_equal ["5", ""], [transport["content-length"], transport.body]

    [204, 304].each do |status|
      transport = call do |_, response|
        response.status = status
        response.deliver("ignored")
      end
      assert_equal [status, "", nil], [transport.status, transport.body, transport["content-length"]]
      assert transport.ended?
    end

    # 204 drops an explicit content-length (RFC 9110 8.6), 304 keeps it,
    # and 205 sends no content with content-length: 0 (RFC 9110 15.3.6).
    transport = call do |_, response|
      response.status = 204
      response["content-length"] = "5"
      response.deliver("hello")
    end
    assert_equal [204, "", nil], [transport.status, transport.body, transport["content-length"]]
    assert transport.ended?

    transport = call do |_, response|
      response.status = 304
      response["content-length"] = "5"
      response.finish
    end
    assert_equal [304, "", "5"], [transport.status, transport.body, transport["content-length"]]
    assert transport.ended?

    transport = call do |_, response|
      response.status = 205
      response["content-length"] = "5"
      response.deliver("hello")
    end
    assert_equal [205, "", "0"], [transport.status, transport.body, transport["content-length"]]
    assert transport.ended?

    transport = call do |_, response|
      response.status = 205
      response.write("ignored")
      response.finish
    end
    assert_equal [205, "", "0"], [transport.status, transport.body, transport["content-length"]]
    assert transport.ended?
  end

  def test_fields
    transport = call do |_, response|
      response["x-a"] = "1"
      response["x-a"] = "2"
      response.add("set-cookie", "a=1")
      response.add("set-cookie", "b=2")
      assert_equal "2", response["x-a"]
      assert_equal 3, response.fields.count
      response.finish
    end

    assert_equal [["x-a", "2"], ["set-cookie", "a=1"], ["set-cookie", "b=2"]], transport.fields
  end

  def test_field_names_go_out_in_lowercase
    transport = call do |_, response|
      response["Content-Type"] = "text/plain"
      response.add("Set-Cookie", "a=1")
      assert_equal "text/plain", response["CONTENT-TYPE"]
      response.finish
    end

    assert_equal [["content-type", "text/plain"], ["set-cookie", "a=1"]], transport.fields
  end

  def test_a_connection_field_in_any_case_is_refused
    call do |_, response|
      response["Connection"] = "close"
      assert_rule("RESPONSE-CONNECTION-FIELD") { response.finish }
    end
  end

  def test_field_and_status_errors
    call do |_, response|
      assert_rule("FIELDS-NAME") { response["x upper"] = "1" }
      assert_rule("FIELDS-VALUE") { response["x-a"] = "a\r\nb" }
      assert_rule("FIELDS-NAME") { response.add(":status", "200") }
      assert_rule("RESPONSE-STATUS") { response.status = 199 }
      assert_rule("RESPONSE-STATUS") { response.status = 600 }
      response.finish
      assert_rule("RESPONSE-HEAD-SENT") { response.status = 500 }
      assert_rule("RESPONSE-HEAD-SENT") { response["x-a"] = "1" }
      assert_rule("RESPONSE-HEAD-SENT") { response.add("x-a", "1") }
      assert_rule("RESPONSE-HEAD-SENT") { response.deliver("x") }
      assert_rule("RESPONSE-FINISHED") { response.write("x") }
    end
  end

  # RFC 9113 8.2.2
  def test_connection_specific_fields_are_refused
    ["connection", "keep-alive", "proxy-connection", "transfer-encoding", "upgrade"].each do |name|
      transport = call do |_, response|
        response[name] = "x"
        assert_rule("RESPONSE-CONNECTION-FIELD") { response.finish }
        refute response.head_sent?
      end
      assert_equal 0, transport.status
    end
  end

  def test_a_repeated_singleton_field_is_refused
    call do |_, response|
      response.add("content-type", "text/plain")
      response.add("content-type", "text/html")
      assert_rule("FIELDS-SINGLETON-REPEATED") { response.write("x") }
    end
  end

  def test_content_length_against_the_bytes_written
    call do |_, response|
      response["content-length"] = "5"
      response.write("abc")
      assert_rule("RESPONSE-CONTENT-LENGTH") { response.write("def") }
      assert_rule("RESPONSE-CONTENT-LENGTH") { response.finish }
      response.write("de")
      response.finish
    end
    call do |_, response|
      response["content-length"] = "5"
      assert_rule("RESPONSE-CONTENT-LENGTH") { response.finish }
    end
  end

  def test_informational_response
    link = Tana::Fields.new(Tana::HTTP2::HPACK::Block.new)
    link.add("link", "</a.css>; rel=preload")
    transport = call do |_, response|
      response.informational(103, link)
      assert_rule("RESPONSE-STATUS") { response.informational(101, link) }
      assert_rule("RESPONSE-STATUS") { response.informational(200, link) }
      refute response.head_sent?
      response.deliver("ok")
      assert_rule("RESPONSE-HEAD-SENT") { response.informational(103, link) }
    end

    assert_equal [[103, [["link", "</a.css>; rel=preload"]]]], transport.informational
    assert_equal 200, transport.status
  end

  def test_deliver_with_trailers
    ["body", ""].each do |body|
      transport = call do |_, response|
        response["content-length"] = body.bytesize.to_s
        response.trailers.add("x-checksum", "abc")
        response.deliver(body)
      end
      assert_nil transport["content-length"]
      assert_equal body, transport.body
      assert_equal [["x-checksum", "abc"]], transport.trailers_sent
      assert transport.ended?
    end
  end

  def test_trailers
    transport = call do |_, response|
      response.write("body")
      response.trailers.add("x-checksum", "abc")
      response.finish
    end
    assert_equal "body", transport.body
    assert_equal [["x-checksum", "abc"]], transport.trailers_sent
    assert transport.ended?

    transport = call do |_, response|
      response.trailers.add("grpc-status", "0")
      response.finish
    end
    assert_equal [200, [["grpc-status", "0"]]], [transport.status, transport.trailers_sent]

    transport = call("HEAD") do |_, response|
      response.trailers.add("x-checksum", "abc")
      response.finish
    end
    assert_nil transport.trailers_sent
    assert transport.ended?
  end

  def test_the_finish_callback_runs_once
    calls = []
    callback = Object.new
    callback.define_singleton_method(:call) { |response| calls << response.status }
    call do |_, response|
      response.on_finish(callback)
      response.write("x")
      assert_empty calls
      response.finish
      response.finish
    end
    call do |_, response|
      response.status = 204
      response.on_finish(callback)
      response.deliver("")
    end
    call("HEAD") do |_, response|
      response.status = 202
      response.on_finish(callback)
      response.write("x")
      response.finish
    end

    assert_equal [200, 204, 202], calls
  end

  def test_cancel
    transport = Tana::Testing::Transport.new
    response = Tana::Response.new(transport, false)
    response.write("a")
    refute response.cancelled?
    transport.cancel

    assert response.cancelled?
    assert_rule("STREAM-CANCELLED") { response.write("b") }
    assert_equal "a", transport.body
  end

  def test_an_app_reads_the_request_and_answers
    app = Object.new
    def app.call(request, response)
      body = request.body.read_all
      response["content-type"] = "text/plain"
      response.deliver("#{request.request_method} #{request.path} #{request.query} #{body.bytesize} #{request["x-token"]}")
    end
    transport = Tana::Testing.call(app, "POST", "/echo?a=1", [["x-token", "t"], ["content-length", "5"]], ["he", "llo"])

    assert_equal "POST /echo a=1 5 t", transport.body
    assert_equal "18", transport["content-length"]
  end

  def test_content_length_checks_before_commit
    ["", "-1", "+1", "3bytes", "1_2", "1,2"].each do |value|
      transport = Tana::Testing::Transport.new
      response = Tana::Response.new(transport, false)
      response["content-length"] = value
      assert_rule("RESPONSE-CONTENT-LENGTH") { response.write("x") }
      refute response.head_sent?
      assert_equal 0, transport.status
    end
    response = Tana::Response.new(Tana::Testing::Transport.new, false)
    response["content-length"] = "10"
    assert_rule("RESPONSE-CONTENT-LENGTH") { response.finish }
    refute response.head_sent?
    response.fields.clear
    response.status = 500
    response.finish
    assert response.finished?
  end

  def test_oversized_first_write_leaves_head_unsent
    transport = Tana::Testing::Transport.new
    response = Tana::Response.new(transport, false)
    response["content-length"] = "2"
    assert_rule("RESPONSE-CONTENT-LENGTH") { response.write("abc") }
    refute response.head_sent?
    assert_equal 0, transport.status
    response.write("a")
    assert_rule("RESPONSE-CONTENT-LENGTH") { response.write("bc") }
    assert response.head_sent?
    assert_equal "a", transport.body
  end

  def test_rejects_float_status_codes
    response = Tana::Response.new(Tana::Testing::Transport.new, false)
    assert_rule("RESPONSE-STATUS") { response.status = 204.5 }
    assert_rule("RESPONSE-STATUS") do
      response.informational(103.5, Tana::Fields.new(Tana::HTTP2::HPACK::Block.new))
    end
  end

  def test_head_304_deliver_does_not_overwrite_content_length_with_zero
    transport = call("HEAD") do |_, response|
      response.status = 304
      response["etag"] = '"v1"'
      response["content-length"] = "5000"
      response.deliver("")
    end
    assert_equal "5000", transport["content-length"], "HEAD 304 overwrote Content-Length: 5000 with 0"
  end

  def test_trailers_reject_forbidden_fields
    %w[content-length host set-cookie trailer content-type content-encoding content-range].each do |name|
      response = Tana::Response.new(Tana::Testing::Transport.new, false)
      response.trailers.add(name, "x")
      assert_raises(Tana::Error, "response.trailers allowed forbidden field #{name}") do
        response.deliver("body")
      end
    end
  end
end
