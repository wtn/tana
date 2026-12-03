require "support/captures_helper"

class TestCaptures < Minitest::Test
  include CapturesTest

  Frame = Tana::HTTP2::Frame

  UA = ["user-agent", "curl/8.7.1"].freeze
  ANY = ["accept", "*/*"].freeze
  JSON = ["accept", "application/json"].freeze

  # The fields curl sends after the pseudo-header fields for the five
  # requests of the plain scenario.
  PATHS = ["/", "/api/rooms/1/messages?before=42", "/api/rooms/1/messages", "/api/me", "/api/rooms/1/messages?before=41"].freeze
  METHODS = ["GET", "GET", "POST", "GET", "GET"].freeze
  CLIENT_FIELDS = [
    [UA, ANY],
    [UA, JSON],
    [UA, ANY, ["content-type", "application/json"], ["content-length", "16"]],
    [UA, ANY, ["authorization", "Bearer abc.def.ghi"], ["cookie", "session=s1; theme=dark"]],
    [UA, JSON],
  ].freeze

  def fields_of(name)
    replay(name).requests.map { |request| pairs(request.fields) }
  end

  def test_each_capture_passes_the_frame_checks_and_decodes
    names = Dir.glob(File.join(CAPTURES, "*.txt")).map { |path| File.basename(path, ".txt") }.sort

    assert_operator names.length, :>=, 30
    names.each do |name|
      capture = replay(name)

      refute_empty capture.requests, name
      assert_empty capture.frame_types.keys - [Frame::DATA, Frame::HEADERS, Frame::SETTINGS, Frame::WINDOW_UPDATE, Frame::CONTINUATION], name
    end
  end

  def test_curl
    expected = Array.new(5) do |i|
      [[":method", METHODS[i]], [":scheme", "http"], [":authority", "127.0.0.1:47380"], [":path", PATHS[i]]] + CLIENT_FIELDS[i]
    end

    ["curl-plain", "curl-bare", "curl-table-size-0", "curl-resize"].each { |name| assert_equal expected, fields_of(name), name }
    assert_equal 16, replay("curl-plain").requests[2].data_length
  end

  # An HTTP/1.1 client arrives with a host field and :scheme https, an
  # HTTP/2 client with :authority and :scheme http.
  def test_haproxy
    forwarded = ["forwarded", "proto=http;host=\"127.0.0.1:47381\";for=127.0.0.1"]
    from_http1 = Array.new(5) do |i|
      [[":method", METHODS[i]], [":scheme", "https"], [":path", PATHS[i]], ["host", "127.0.0.1:47381"]] + CLIENT_FIELDS[i] + [forwarded]
    end
    from_http2 = Array.new(5) do |i|
      [[":method", METHODS[i]], [":scheme", "http"], [":authority", "127.0.0.1:47381"], [":path", PATHS[i]]] + CLIENT_FIELDS[i] + [forwarded]
    end
    upgrade = [
      [":method", "CONNECT"], [":scheme", "https"], [":authority", "127.0.0.1:47381"], [":path", "/cable"],
      [":protocol", "websocket"], ["sec-websocket-key", "dGhlIHNhbXBsZSBub25jZQ=="], ["sec-websocket-version", "13"],
      ["sec-websocket-protocol", "chat"], ["origin", "http://127.0.0.1:47381"], forwarded,
    ]

    assert_equal from_http1 + from_http2 + [upgrade], fields_of("haproxy-plain")
    ["haproxy-bare", "haproxy-table-size-0", "haproxy-resize"].each do |name|
      assert_equal from_http1 + from_http2, fields_of(name), name
    end
  end

  # nginx sends :authority after :path, then the configured forwarded
  # field, then content-length, then the fields of the client.
  def test_nginx
    forwarded = ["forwarded", "for=127.0.0.1;proto=http;host=\"127.0.0.1:47382\""]
    expected = Array.new(5) do |i|
      length = CLIENT_FIELDS[i].select { |name, _| name == "content-length" }
      [[":method", METHODS[i]], [":scheme", "http"], [":path", PATHS[i]], [":authority", "127.0.0.1:47382"], forwarded] +
        length + (CLIENT_FIELDS[i] - length)
    end

    ["nginx-plain", "nginx-bare", "nginx-table-size-0", "nginx-resize"].each do |name|
      assert_equal expected + expected, fields_of(name), name
    end
  end

  def test_first_settings
    assert_equal [{ 3 => 100, 4 => 10_485_760, 2 => 0 }], replay("curl-plain").settings
    assert_equal({ 2 => 0, 8 => 1, 4 => 16_384, 3 => 100 }, replay("haproxy-plain").settings[0])
    assert_equal [{ 1 => 0, 2 => 0, 4 => 2_147_483_647 }], replay("nginx-plain").settings
  end

  # RFC 7541 4.2: the size updates after an acknowledged
  # SETTINGS_HEADER_TABLE_SIZE.
  def test_size_updates_after_a_lowered_table_size
    updates = ->(name) { replay(name).requests.map(&:size_updates).reject(&:empty?) }

    assert_equal [], updates.call("curl-plain")
    assert_equal [[0]], updates.call("curl-table-size-0")
    assert_equal [[0, 4096]], updates.call("curl-resize")
    assert_equal [[0]], updates.call("haproxy-table-size-0")
    assert_equal [[0]], updates.call("haproxy-resize")
    assert_equal [], updates.call("nginx-table-size-0")
    assert_equal [], updates.call("nginx-resize")
  end

  # nginx sends no size update after it acknowledged a table size of 0,
  # which RFC 9113 4.3.1 makes a connection error. Tana does not lower
  # SETTINGS_HEADER_TABLE_SIZE for this reason.
  def test_nginx_sends_no_size_update_after_a_lowered_table_size
    NO_SIZE_UPDATE.each do |name|
      assert_rule("HPACK-UPDATE-MISSING") { replay(name, acks: true) }
      assert_equal 10, replay(name).requests.length
    end
  end

  def test_haproxy_fills_the_table_and_curl_reads_from_the_table
    assert_equal 2460, replay("haproxy-plain").table_sizes.max
    assert_equal 324, replay("curl-plain").table_sizes.max
  end

  def test_uploads
    megabyte = 1_048_576
    lengths = ->(name) { replay(name).requests.map { |request| [request.fields["content-length"], request.data_length] } }

    assert_equal [["1048576", megabyte], [nil, 1_048_807], [nil, megabyte], ["1048576", megabyte]], lengths.call("curl-upload")
    assert_equal(
      [
        ["1048576", megabyte], ["1048576", megabyte], [nil, 1_048_737], [nil, megabyte], ["1048576", megabyte],
        [nil, megabyte], [nil, megabyte], ["1048576", megabyte],
      ],
      lengths.call("haproxy-upload"),
    )

    nginx = replay("nginx-upload").requests
    unbuffered = nginx.select { |request| request.fields[":path"] == "/upload" }
    buffered = nginx.select { |request| request.fields[":path"] == "/buffered/upload" }
    assert_equal 8, unbuffered.length
    assert_equal 4, unbuffered.count { |request| request.fields["content-length"].nil? }
    assert_equal 8, buffered.length
    buffered.each { |request| assert_equal request.data_length.to_s, request.fields["content-length"] }
  end

  def test_haproxy_forwards_expect
    assert_equal 1, replay("haproxy-upload").requests.count { |request| request.fields["expect"] == "100-continue" }
    assert_equal 0, replay("nginx-upload").requests.count { |request| request.fields.include?("expect") }
  end

  # RFC 9113 8.2.3
  def test_cookie_fields_are_joined
    curl = replay("curl-cookies").requests[0].fields

    assert_equal ["a=1", "b=2", "c=3"], curl.values("cookie")
    assert_equal "a=1; b=2; c=3", curl["cookie"]

    ["haproxy-cookies", "nginx-cookies"].each do |name|
      from_http1, from_http2 = replay(name).requests.take(2).map(&:fields)

      assert_equal ["a=1", "b=2", "c=3"], from_http1.values("cookie"), name
      assert_equal ["a=1; b=2; c=3"], from_http2.values("cookie"), name
      assert_equal from_http2["cookie"], from_http1["cookie"], name
    end
  end

  def test_a_large_cookie_arrives_in_a_continuation_frame
    ["curl-cookies", "haproxy-cookies", "nginx-cookies"].each do |name|
      large = replay(name).requests.select { |request| request.frames > 1 }

      refute_empty large, name
      large.each do |request|
        assert_equal 2, request.frames, name
        assert_equal 22_004, request.fields["cookie"].bytesize, name
        assert request.fields["cookie"].start_with?("big="), name
      end
    end
  end

  def test_repeated_fields_from_curl
    requests = replay("curl-repeat").requests.map(&:fields)

    assert_equal ["text/html", "application/json"], requests[0].values("accept")
    assert_equal "192.0.2.1, 198.51.100.2", requests[1]["x-forwarded-for"]
    assert_equal ["application/json", "text/plain"], requests[2].values("content-type")
    assert_equal ["2", "2"], requests[3].values("content-length")
    assert_equal "a.example", requests[4][":authority"]
    assert_equal "1", requests[5]["x_under"]
    assert_equal "padded value  ", requests[6]["x-space"]
    assert_rule("FIELDS-SINGLETON-REPEATED") { requests[2].check }
    assert_rule("FIELDS-SINGLETON-REPEATED") { requests[3].check }
    [0, 1, 4, 5, 6].each { |i| requests[i].check }
  end

  # The proxies forward a repeated content-type, and no repeated
  # content-length or host.
  def test_repeated_fields_from_the_proxies
    ["haproxy-repeat", "nginx-repeat"].each do |name|
      requests = replay(name).requests.map(&:fields)
      refused = requests.select do |fields|
        fields.check
        false
      rescue Tana::Error => e
        assert_equal "FIELDS-SINGLETON-REPEATED", e.rule
        true
      end

      assert_equal 2, refused.length, name
      refused.each { |fields| assert_equal ["application/json", "text/plain"], fields.values("content-type"), name }
      requests.each do |fields|
        assert_operator fields.values("content-length").length, :<=, 1, name
        assert_operator fields.values("host").length + fields.values(":authority").length, :==, 1, name
      end
    end
  end

  def test_underscore_and_whitespace_through_the_proxies
    haproxy = replay("haproxy-repeat").requests.map(&:fields)
    nginx = replay("nginx-repeat").requests.map(&:fields)

    assert_equal 2, haproxy.count { |fields| fields["x_under"] == "1" }
    assert_equal 0, nginx.count { |fields| fields.include?("x_under") }
    assert_equal ["padded value", "padded value"], haproxy.filter_map { |fields| fields["x-space"] }
    assert_equal ["padded value", "  padded value  "], nginx.filter_map { |fields| fields["x-space"] }
  end

  def test_chrome_through_haproxy
    page = replay("chrome-plain").requests[0].fields

    assert_equal "GET", page[":method"]
    assert_equal "/", page[":path"]
    assert_includes page["user-agent"], "Chrome/158"
    assert_equal "?0", page["sec-ch-ua-mobile"]
    assert_equal "navigate", page["sec-fetch-mode"]
    assert_equal "gzip, deflate, br, zstd", page["accept-encoding"]
    page.check
  end
end
