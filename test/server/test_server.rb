require "support/server_helper"
require "timeout"

class TestServer < Minitest::Test
  include ServerTest

  def test_get
    start_server
    response = client.request("GET", "/")

    assert_equal 200, response.status
    assert_equal "hello", response.body
    assert_equal "text/plain", response.fields["content-type"]
    assert_equal "5", response.fields["content-length"]
    assert_match(/\A\w{3}, \d\d \w{3} \d{4} \d\d:\d\d:\d\d GMT\z/, response.fields["date"])
  end

  def test_requests_on_one_connection_and_on_several
    start_server
    first = client
    second = client

    10.times do |i|
      assert_equal "hello", (i.even? ? first : second).request("GET", "/").body
    end
    assert_equal 2, @server.connection_count
  end

  def test_form_query_and_cookies
    start_server
    body = "title=caf%C3%A9&n=1"
    fields = [["content-type", "application/x-www-form-urlencoded"], ["cookie", "sid=abc; nameless"], ["content-length", body.bytesize.to_s]]
    response = client.request("POST", "/form?q=100%", fields, body)

    assert_equal 200, response.status
    assert_equal "title=café|n=1", response.body.force_encoding(Encoding::UTF_8)
    assert_equal "100%", response.fields["x-q"]
    assert_equal "abc", response.fields["x-sid"]
    assert_equal 1, @server.counters.event("cookie.skipped")
  end

  def test_multipart_form
    start_server
    body = "--b\r\nContent-Disposition: form-data; name=\"title\"\r\n\r\ncafé\r\n--b--\r\n".b
    response = client.request("POST", "/form", [["content-type", "multipart/form-data; boundary=b"], ["content-length", body.bytesize.to_s]], body)

    assert_equal 200, response.status
    assert_equal "title=café", response.body.force_encoding(Encoding::UTF_8)
    assert_equal 0, @server.counters.event("cookie.skipped")
  end

  def upload_body
    "--b\r\nContent-Disposition: form-data; name=\"upload\"; filename=\"a.txt\"\r\nContent-Type: text/plain\r\n\r\nfile data\r\n--b--\r\n"
  end

  def test_upload_files_are_removed_at_the_end_of_the_request
    start_server
    body = upload_body
    response = client.request("POST", "/upload", [["content-type", "multipart/form-data; boundary=b"], ["content-length", body.bytesize.to_s]], body)
    path = @app.seen.pop

    assert_equal "a.txt 9 file data", response.body
    assert_includes path, "tana-upload"
    20.times { break unless File.exist?(path); sleep(0.01) }
    refute File.exist?(path)
  end

  def test_upload_files_are_removed_after_an_app_error
    start_server
    body = upload_body
    response = client.request("POST", "/upload-raise", [["content-type", "multipart/form-data; boundary=b"], ["content-length", body.bytesize.to_s]], body)
    path = @app.seen.pop

    assert_equal 500, response.status
    20.times { break unless File.exist?(path); sleep(0.01) }
    refute File.exist?(path)
  end

  # A content-length above Config#max_body_size: 413 before the body
  # is read.
  def test_content_length_above_the_body_limit_is_a_413
    start_server { |config| config.max_body_size = 1000 }
    connection = client
    connection.send_headers(1, [[":method", "POST"], [":scheme", "http"], [":authority", "localhost"], [":path", "/echo"], ["content-length", "1001"]], false)
    response = Tana::Client::Response.new
    connection.send(:read_response, 1, response)

    assert_equal [413, "LIMIT-BODY", "text/plain"], [response.status, response.body, response.fields["content-type"]]
    assert_equal 1, @server.counters.event("limit.body")
    assert_equal "x" * 1000, connection.request("POST", "/echo", [["content-length", "1000"]], "x" * 1000).body
  end

  # A body with no content-length that passes the limit while the app
  # waits for it: 413, and the app sees a cancelled stream.
  def test_streamed_body_above_the_limit_is_a_413
    start_server do |config|
      config.max_body_size = 2_000_000
      config.stream_request_bodies = true
    end
    connection = client
    response = connection.request("POST", "/count", [], "u" * 3_000_000)

    assert_equal [413, "LIMIT-BODY"], [response.status, response.body]
    assert_equal "hello", connection.request("GET", "/").body
    assert_equal "2000000 -1", connection.request("POST", "/count", [], "u" * 2_000_000).body
  end

  def test_body_limit_does_not_apply_to_a_tunnel
    start_server { |config| config.max_body_size = 10 }
    connection = client
    pairs = [[":method", "CONNECT"], [":scheme", "http"], [":authority", "localhost"], [":path", "/cable"], [":protocol", "websocket"], ["sec-websocket-version", "13"]]
    connection.send_headers(1, pairs, false)
    response = Tana::Client::Response.new
    connection.send(:read_stream_frame, 1, response) until response.status != 0

    assert_equal 200, response.status
    connection.send_data(1, Tana::WebSocket.append_masked("".b, Tana::WebSocket::TEXT, "x" * 100, true, "\x01\x02\x03\x04".b), false)
    connection.send(:read_stream_frame, 1, response) until response.body.bytesize >= 107

    assert_includes response.body, "echo #{"x" * 100}"
  end

  # RFC 9110 6.6.1: a response the server writes itself has a date
  # field, as a response of the app has.
  def test_refusals_of_the_server_have_a_date_field
    start_server { |config| config.max_body_size = 10 }
    connection = client
    refused = connection.request("GET", "/", [["connection", "close"]])
    large = connection.request("POST", "/echo", [], "x" * 11)

    assert_equal [400, 413], [refused.status, large.status]
    [refused, large, connection.request("GET", "/")].each do |response|
      assert_match(/\A\w{3}, \d{2} \w{3} \d{4} \d{2}:\d{2}:\d{2} GMT\z/, response.fields["date"])
    end
  end

  def test_a_form_outside_the_policy_is_a_400_with_the_rule
    start_server
    connection = client
    [
      ["/form", "application/x-www-form-urlencoded", "a=%FF", 400, "QUERY-UTF8"],
      ["/form?q=%FF", "application/x-www-form-urlencoded", "a=1", 400, "QUERY-UTF8"],
      ["/form", "multipart/form-data; boundary=b", "--b\r\n", 400, "MULTIPART-TRUNCATED"],
      ["/form", "multipart/form-data; boundary=b", "--b\r\nContent-Disposition: form-data; name=\"f\"; filename=\"a\"\r\n\r\nx\r\n--b--", 400, "MULTIPART-FILE"],
      ["/form", "text/html;", "a=1", 400, "CONTENT-TYPE-EMPTY-PARAMETER"],
      ["/form", "application/x-www-form-urlencoded; charset=iso-8859-1", "a=1", 415, "REQUEST-CHARSET"],
    ].each do |target, type, body, status, rule|
      response = connection.request("POST", target, [["content-type", type], ["content-length", body.bytesize.to_s]], body)

      assert_equal status, response.status, rule
      assert_equal rule, response.body
      assert_equal "text/plain", response.fields["content-type"]
    end
    assert_equal 6, @server.counters.event("rejected.input")
    assert_equal "hello", connection.request("GET", "/").body
  end

  def test_a_form_error_after_the_head_resets_the_stream
    start_server
    connection = client
    body = "a=%FF"
    response = connection.request("POST", "/form-late", [["content-type", "application/x-www-form-urlencoded"], ["content-length", body.bytesize.to_s]], body)

    assert_equal Frame::INTERNAL_ERROR, response.reset_code
    assert_equal "hello", connection.request("GET", "/").body
  end

  def test_post_with_a_buffered_body
    start_server
    body = "b" * 300_000
    response = client.request("POST", "/echo", [["content-length", body.bytesize.to_s]], body)

    assert_equal 200, response.status
    assert_equal body, response.body
    assert_equal "300000", response.fields["x-length"]
    assert_equal "", response.fields["x-address"]
  end

  def test_a_buffered_body_without_content_length_has_a_known_length
    start_server
    response = client.request("POST", "/echo", [], "abc")

    assert_equal ["abc", "3"], [response.body, response.fields["x-length"]]
  end

  def test_an_upload_above_the_buffer_limit_streams_to_the_app
    start_server do |config|
      config.body_buffer_limit = 100_000
      config.stream_request_bodies = true
    end
    body = "u" * 3_000_000

    assert_equal "3000000 3000000", client.request("POST", "/count", [["content-length", body.bytesize.to_s]], body).body
    assert_equal "3000000 -1", client.request("POST", "/count", [], body).body
  end

  def test_a_large_response_within_the_windows_of_the_client
    start_server
    response = client.request("GET", "/big?2000000")

    assert_equal 200, response.status
    assert_equal 2_000_000, response.body.bytesize
    assert_equal "2000000", response.fields["content-length"]
  end

  def test_streamed_response_with_trailers
    start_server
    response = client.request("GET", "/stream")

    assert_equal "chunk 0\nchunk 1\nchunk 2\n", response.body
    assert_nil response.fields["content-length"]
    assert_equal "abc", response.trailers["x-checksum"]
  end

  def test_head
    start_server
    response = client.request("HEAD", "/")

    assert_equal [200, "", "5"], [response.status, response.body, response.fields["content-length"]]
  end

  def test_an_app_that_returns_without_finishing
    start_server
    response = client.request("GET", "/no-finish")

    assert_equal [202, ""], [response.status, response.body]
  end

  def test_an_app_error_before_the_head_is_a_500
    start_server
    one = client
    response = one.request("GET", "/raise")

    assert_equal 500, response.status
    assert_equal "app: app failure", @errors.pop
    assert_equal "hello", one.request("GET", "/").body
  end

  def test_an_app_error_after_the_head_resets_the_stream
    start_server
    one = client
    response = one.request("GET", "/raise-late")

    assert_equal 200, response.status
    assert_equal Frame::INTERNAL_ERROR, response.reset_code
    assert_equal "hello", one.request("GET", "/").body
  end

  # RFC 9113 8.1
  def test_a_response_before_the_end_of_the_request_resets_the_stream_with_no_error
    start_server do |config|
      config.body_buffer_limit = 1000
      config.stream_request_bodies = true
    end
    one = client
    one.send_headers(1, [[":method", "POST"], [":scheme", "http"], [":authority", "localhost"], [":path", "/no-read"]], false)
    one.send_data(1, "x" * 5000, false)
    frames = []
    until frames.include?(Frame::RST_STREAM)
      type = one.read_frame
      break if type < 0

      one.handle
      frames << type
    end

    assert_equal [Frame::HEADERS, Frame::DATA, Frame::RST_STREAM], frames - [Frame::SETTINGS, Frame::WINDOW_UPDATE]
    assert_equal Frame::NO_ERROR, Frame.uint32(one.frame_payload, 0)
  end

  def test_a_reset_by_the_client_cancels_the_app
    start_server
    one = client
    one.send_headers(1, [[":method", "GET"], [":scheme", "http"], [":authority", "localhost"], [":path", "/cancelled"]], true)

    assert_equal "started", @app.seen.pop
    one.send_frame(Frame::RST_STREAM, 0, 1, [Frame::CANCEL].pack("N"))
    assert_equal "STREAM-CANCELLED", @app.seen.pop
    assert_empty @errors
  end

  def test_a_closed_connection_cancels_the_app
    start_server
    one = client
    one.send_headers(1, [[":method", "GET"], [":scheme", "http"], [":authority", "localhost"], [":path", "/cancelled"]], true)

    assert_equal "started", @app.seen.pop
    one.close
    assert_equal "STREAM-CANCELLED", @app.seen.pop
  end

  def test_concurrent_streams_on_one_connection
    start_server
    one = client
    get = ->(path) { [[":method", "GET"], [":scheme", "http"], [":authority", "localhost"], [":path", path]] }
    one.send_headers(1, get.call("/hold"), true)
    one.send_headers(3, get.call("/hold"), true)
    2.times { @app.seen.pop }
    response = one.request("GET", "/")
    assert_equal "hello", response.body

    2.times { @app.release }
    ended = []
    while ended.length < 2
      type = one.read_frame
      break if type < 0

      one.handle
      ended << one.frame_stream_id if type == Frame::HEADERS
    end
    assert_equal [1, 3], ended.sort
  end

  def test_requests_above_the_thread_bound_are_refused
    start_server do |config|
      config.max_threads = 1
      config.max_queue = 0
    end
    one = client
    one.send_headers(1, [[":method", "GET"], [":scheme", "http"], [":authority", "localhost"], [":path", "/hold"]], true)
    @app.seen.pop
    response = one.request("GET", "/")

    assert_equal Frame::REFUSED_STREAM, response.reset_code
    assert_equal 1, @server.counters.event("refused.pool")
    @app.release
  end

  def test_a_malformed_request_and_a_connection_error
    start_server
    one = client
    response = one.request("GET", "/", [["connection", "close"]])
    assert_equal [400, "REQUEST-CONNECTION-FIELD\n"], [response.status, response.body]
    response = one.request("GET", "/", [["x_under", "1"]])
    assert_equal [400, "REQUEST-FIELD-UNDERSCORE\n"], [response.status, response.body]
    assert_equal "hello", one.request("GET", "/").body

    one.send_frame(Frame::PING, 0, 3, "12345678")
    one.read_to_close
    assert_equal Frame::PROTOCOL_ERROR, one.goaway_code
  end

  def test_stop_sends_goaway_and_waits_for_the_open_request
    start_server
    one = client
    one.send_headers(1, [[":method", "GET"], [":scheme", "http"], [":authority", "localhost"], [":path", "/hold"]], true)
    @app.seen.pop
    stopper = Thread.new { @server.stop(5.0) }
    sleep 0.05
    @app.release
    frames = []
    while (type = one.read_frame) >= 0
      one.handle
      frames << type
    end
    stopper.join(5)

    assert_equal Frame::NO_ERROR, one.goaway_code
    assert_equal 1, one.goaway_last_stream_id
    assert_includes frames, Frame::HEADERS
    assert_equal 0, @server.connection_count
    refute File.exist?(@path)
    @server = nil
  end

  def test_a_malformed_proxy_field_from_a_trusted_peer_is_a_400
    start_server { |config| config.proxy = Tana::Server::Proxy.new(Tana::Server::Proxy::FORWARDED, [], unix: true) }
    one = client

    assert_equal "203.0.113.9", one.request("POST", "/echo", [["forwarded", "for=203.0.113.9"]], "x").fields["x-address"]
    assert_equal 400, one.request("POST", "/echo", [["forwarded", "for=bad address"]], "x").status
    assert_match(/\Aproxy field: /, @errors.pop)
  end

  # Many streams on several connections, with bodies in both directions.
  def test_concurrent_connections_and_streams
    start_server { |config| config.max_threads = 64 }
    results = Queue.new
    threads = Array.new(6) do |n|
      Thread.new do
        one = Tana::Client.unix(@path, timeout: 10.0)
        one.start
        40.times do |i|
          body = (65 + ((n + i) % 26)).chr * (1 + ((i * 7919) % 70_000))
          response = one.request("POST", "/echo", [], body)
          results << (response.status == 200 && response.body == body)
        end
        one.close
      end
    end
    threads.each { |thread| thread.join(30) or flunk("a client thread did not end") }

    assert_equal 240, results.size
    assert Array.new(240) { results.pop }.all?
    assert_empty @errors
  end

  # App threads, the reader thread and the writer thread write one
  # socket. The frames of each response arrive whole and in the order
  # the engine made them, which the HPACK decoder of the client checks.
  def test_concurrent_responses_on_one_connection_keep_frame_order
    start_server { |config| config.max_threads = 25 }
    one = client
    one.send_frame(Frame::SETTINGS, 0, 0, [Frame::SETTINGS_INITIAL_WINDOW_SIZE, 0x7fffffff].pack("nN"))
    one.send_frame(Frame::WINDOW_UPDATE, 0, 0, [0x7fff0000].pack("N"))
    ids = Array.new(24) { |i| (i * 2) + 1 }
    3.times do |round|
      ids.each do |id|
        stream = id + (round * 48)
        one.send_headers(stream, [[":method", "GET"], [":scheme", "http"], [":authority", "localhost"], [":path", "/big?150000"], ["x-round", round.to_s]], true)
      end
      sizes = Hash.new(0)
      statuses = {}
      ended = 0
      while ended < ids.length
        type = one.read_frame
        flunk("the connection ended") if type < 0
        one.handle
        if type == Frame::HEADERS
          block = Tana::HTTP2::HPACK::Block.new
          one.decoder.decode(one.frame_payload, 0, one.frame_payload.bytesize, block)
          statuses[one.frame_stream_id] = Tana::Fields.new(block)[":status"]
        elsif type == Frame::DATA
          sizes[one.frame_stream_id] += one.frame_payload.bytesize
          ended += 1 if one.frame_flags & Frame::FLAG_END_STREAM != 0
        end
      end

      assert_equal ["200"], statuses.values.uniq
      assert_equal [150_000], sizes.values.uniq
      assert_equal ids.length, sizes.length
    end
    assert_empty @errors
  end

  def test_the_app_runs_on_a_named_thread_with_the_configured_priority
    start_server
    assert_equal "tana app -3", client.request("GET", "/thread").body
    @server.stop(1.0)

    start_server { |config| config.app_priority = 0 }
    assert_equal "tana app 0", client.request("GET", "/thread").body
  end

  # The reader of a connection runs the app for a request itself, after
  # a spare thread took over the reading.
  def test_the_reader_of_a_connection_runs_the_request
    start_server
    one = client
    5.times { assert_equal "hello", one.request("GET", "/").body }

    assert_operator @server.counters.event("dispatch.reader"), :>=, 3
    assert_equal 5, @server.counters.event("dispatch.reader") + @server.counters.event("dispatch.pool")
    assert_operator @server.pool.spares, :>=, 1
  end

  def test_tcp_listener_and_peer_address
    start_server
    port = @server.listen_tcp("127.0.0.1", 0)
    @server.start
    one = Tana::Client.tcp("127.0.0.1", port)
    one.start
    @clients << one

    assert_equal "127.0.0.1", one.request("POST", "/echo", [], "x").fields["x-address"]
  end

  def test_health_with_zero_client_window_delivers_body_without_premature_reset
    start_server { |config| config.health_path = "/up" }
    one = client
    one.send_frame(Frame::SETTINGS, 0, 0, [Frame::SETTINGS_INITIAL_WINDOW_SIZE, 0].pack("nN"))
    sleep(0.05)
    one.send_headers(1, [[":method", "GET"], [":scheme", "http"], [":authority", "localhost"], [":path", "/up"]], true)
    sleep(0.05)
    one.send_frame(Frame::WINDOW_UPDATE, 0, 1, [1024].pack("N"))

    got_rst = false
    body = "".b
    Timeout.timeout(1.5) do
      loop do
        ft = one.read_frame
        break if ft < 0

        if ft == Frame::RST_STREAM && one.frame_stream_id == 1 && body.empty?
          got_rst = true
          break
        elsif ft == Frame::DATA && one.frame_stream_id == 1
          body << one.frame_payload
          break if (one.frame_flags & Frame::FLAG_END_STREAM) != 0
        end
      end
    end
    refute got_rst, "/up emitted RST_STREAM before delivering promised Content-Length body when window was 0"
    assert_equal "ok\n", body
  end

  def test_zero_ping_interval_disables_pings_without_flood_loop
    start_server { |config| config.ping_interval = 0.0 }
    one = client
    one.send_headers(1, [[":method", "GET"], [":scheme", "http"], [":authority", "localhost"], [":path", "/hold"]], true)
    assert @app.seen.pop(timeout: 1.0)

    pings = 0
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 0.1
    while Process.clock_gettime(Process::CLOCK_MONOTONIC) < deadline
      ft =
        begin
          Timeout.timeout(0.05) { one.read_frame }
        rescue Timeout::Error, IO::TimeoutError
          nil
        end
      break if ft.nil? || ft < 0

      if ft == Frame::PING && (one.frame_flags & Frame::FLAG_ACK) == 0
        pings += 1
        one.send_frame(Frame::PING, Frame::FLAG_ACK, 0, one.frame_payload)
        break if pings > 5
      end
    end
    assert_equal 0, pings, "ping_interval=0.0 triggered a continuous PING storm (#{pings}+ PINGs in 100ms)"
  ensure
    @app&.release
  end

  def test_rejects_unsupported_expect_with_417
    start_server
    resp = client.request("POST", "/echo", [["expect", "unknown-token"]], "body")
    assert_equal 417, resp.status, "HTTP/2 answered #{resp.status} instead of 417 for unsupported Expect header"
  end
end
