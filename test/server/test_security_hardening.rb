require "test_helper"
require "tmpdir"
require "socket"
require "zlib"
require "tana/client"
require "tana/rack"
require "tana/send_file"
require "tana/server/reactor"
require "tana/server/tls"
require "tana/server/request_log"
require "tana/websocket/connection"
require "tana/websocket/deflate"
require "tana/testing/transport"
require "support/connection_helper"

class TestSecurityHardening < Minitest::Test
  include TanaTest
  include ConnectionTest

  Frame = Tana::HTTP2::Frame

  def test_hpack_literal_indexing_bomb_and_closed_reset_rate_limit
    decoder = Tana::HTTP2::HPACK::Decoder.new(max_table_size: 4096, max_header_list_size: 4096)
    # Insert one ~4000-byte unknown header name at index 62.
    name = "x-" + ("a" * 3998)
    wire = "\x40".b + encode_hpack_int(name.bytesize, 7) + name + "\x00".b
    block = Tana::HTTP2::HPACK::Block.new
    decoder.decode(wire, 0, wire.bytesize, block)

    # Repeat literal-with-indexing referencing index 62 (0x7e 0x00) to exceed 2x copy limit.
    bomb = ("\x7e\x00".b * 20)
    assert_rule("HPACK-LIST-OVERFLOW") { decoder.decode(bomb, 0, bomb.bytesize, Tana::HTTP2::HPACK::Block.new) }

    # Non-indexed literals past max_header_list_size skip dynamic-table name copies.
    decoder2 = Tana::HTTP2::HPACK::Decoder.new(max_table_size: 4096, max_header_list_size: 4096)
    decoder2.decode(wire, 0, wire.bytesize, Tana::HTTP2::HPACK::Block.new)
    non_indexed = ("\x0f\x2f\x00".b * 100)
    assert_rule("HPACK-LIST-SIZE") { decoder2.decode(non_indexed, 0, non_indexed.bytesize, Tana::HTTP2::HPACK::Block.new) }

    # Repeated HEADERS on CLOSED_SENT_RESET stream hit LIMIT-REFUSALS.
    peer = started(refusal_limit: 2)
    peer.headers(1, [[":method", "GET"], [":scheme", "http"], [":authority", "x"], [":path", "bad"]], end_stream: true)
    assert_equal [:refused, 1, 400, "REQUEST-PATH-FORM"], peer.events.first
    peer.headers(1, [[":method", "GET"], [":scheme", "http"], [":authority", "x"], [":path", "/"]], end_stream: true)
    peer.headers(1, [[":method", "GET"], [":scheme", "http"], [":authority", "x"], [":path", "/"]], end_stream: true)
    assert peer.connection.closed?
    assert_equal [:close, 0, Frame::ENHANCE_YOUR_CALM, "LIMIT-REFUSALS"], peer.events.last
  end

  def test_http2_settings_entry_cap_and_window_update_coalescing_and_rate_limit
    # > 64 entries in one SETTINGS frame is rejected.
    peer = started
    payload = String.new(encoding: Encoding::BINARY)
    65.times { payload << [Frame::SETTINGS_INITIAL_WINDOW_SIZE, 65_535].pack("nN") }
    peer.feed(wire_frame(Frame::SETTINGS, 0, 0, payload))
    assert peer.connection.closed?
    assert_equal [:close, 0, Frame::ENHANCE_YOUR_CALM, "LIMIT-SETTINGS"], peer.events.last

    # Many WINDOW_UPDATE(0) frames coalesce into one EVENT_WINDOW per receive batch.
    peer2 = started(window_update_limit: 5)
    batch = String.new(encoding: Encoding::BINARY)
    5.times { batch << wire_frame(Frame::WINDOW_UPDATE, 0, 0, [1024].pack("N")) }
    peer2.feed(batch)
    window_events = peer2.events.select { |ev| ev[0] == :window }
    assert_equal 1, window_events.size
    refute peer2.connection.closed?

    # Flooding small WINDOW_UPDATE frames (< 1024) trips LIMIT-WINDOW-UPDATES.
    small = String.new(encoding: Encoding::BINARY)
    6.times { small << wire_frame(Frame::WINDOW_UPDATE, 0, 0, [1].pack("N")) }
    peer2.feed(small)
    assert peer2.connection.closed?
    assert_equal [:close, 0, Frame::ENHANCE_YOUR_CALM, "LIMIT-WINDOW-UPDATES"], peer2.events.last
  end

  def test_http2_early_refusal_flood_closes_connection
    [Tana::Server, Tana::Server::Reactor].each do |klass|
      config = Tana::Server::Config.new
      config.max_body_size = 100
      config.goaway_delay = 0.0
      config.drain_timeout = 1.0
      config.error_handler = ->(_err, _ctx) {}
      server = klass.new(->(_req, res) { res.deliver("ok") }, config)
      Dir.mktmpdir do |dir|
        path = File.join(dir, "h2.sock")
        server.listen_unix(path)
        server.start
        begin
          client = Tana::Client.unix(path, timeout: 2)
          client.start
          begin
            # Send > 100 oversized Content-Length requests on one connection.
            105.times do |i|
              id = (i * 2) + 1
              client.send_headers(
                id,
                [[":method", "POST"], [":scheme", "http"], [":authority", "x"], [":path", "/"], ["content-length", "999999"]],
                false,
              )
            rescue IOError, SystemCallError
              break
            end
            # Connection should close with ENHANCE_YOUR_CALM GOAWAY.
            closed = false
            deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 2.0
            while Process.clock_gettime(Process::CLOCK_MONOTONIC) < deadline
              begin
                reply = client.request("GET", "/")
                break if reply.status == 200
              rescue Tana::Error, IOError, SystemCallError
                closed = true
                break
              end
            end
            assert closed, "#{klass}: expected connection to close on 413 flood"
          ensure
            client.close
          end
        ensure
          server.stop(1.0)
        end
      end
    end
  end

  def test_http2_preconsumed_body_capped_by_connection_window
    [Tana::Server, Tana::Server::Reactor].each do |klass|
      config = Tana::Server::Config.new
      config.body_buffer_limit = 65_536
      config.connection_window_size = 65_536
      config.initial_window_size = 65_536
      config.goaway_delay = 0.0
      config.drain_timeout = 1.0
      config.error_handler = ->(_err, _ctx) {}
      server = klass.new(->(req, res) { res.deliver(req.body.read_all.bytesize.to_s) }, config)
      Dir.mktmpdir do |dir|
        path = File.join(dir, "h2-win.sock")
        server.listen_unix(path)
        server.start
        begin
          client = Tana::Client.unix(path, timeout: 2)
          client.start
          begin
            # Stay within the initial 65_535 connection window before WINDOW_UPDATE arrives.
            chunk = "a" * 15_000
            client.send_headers(1, [[":method", "POST"], [":scheme", "http"], [":authority", "x"], [":path", "/"]], false)
            client.send_data(1, chunk, false)
            client.send_data(1, chunk, false)
            client.send_headers(3, [[":method", "POST"], [":scheme", "http"], [":authority", "x"], [":path", "/"]], false)
            client.send_data(3, chunk, false)
            client.send_data(3, chunk, false)
            # Finishing stream 1 drains its body and releases window cleanly.
            client.send_data(1, "end", true)
            reply = Tana::Client::Response.new
            client.send(:read_response, 1, reply)
            assert_equal "30003", reply.body
            client.send_data(3, "end", true)
            reply3 = Tana::Client::Response.new
            client.send(:read_response, 3, reply3)
            assert_equal "30003", reply3.body
          ensure
            client.close
          end
        ensure
          server.stop(1.0)
        end
      end
    end
  end

  def test_tls_socket_read_nonblock_wait_writable_times_out
    r, w = IO.pipe
    begin
      # Fill pipe write buffer so wait_writable times out.
      fill = "x" * 16_384
      loop do
        res = w.write_nonblock(fill, exception: false)
        break if res == :wait_writable
      end
      fake_ssl = Object.new
      fake_ssl.define_singleton_method(:read_nonblock) { |_size, exception: false| :wait_writable }
      fake_ssl.define_singleton_method(:close) { nil }
      tls_socket = Tana::Server::TLS::Socket.new(fake_ssl, w, 0.05)
      buf = String.new(encoding: Encoding::BINARY)
      t0 = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      assert_nil tls_socket.read_nonblock(1024, buf, exception: false)
      elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - t0
      assert_operator elapsed, :<, 1.0
      assert w.closed?
    ensure
      r.close unless r.closed?
      w.close unless w.closed?
    end
  end

  def test_tls_handshakes_per_address_uses_proxy_v2_client_ip
    config = Tana::Server::Config.new
    config.max_handshakes = 4
    config.max_handshakes_per_address = 1
    config.proxy = Tana::Server::Proxy.new(Tana::Server::Proxy::FORWARDED, ["10.0.0.1"])
    server = Tana::Server.new(->(_req, res) { res.deliver("ok") }, config)
    handshakes = Tana::Server::TLS::Handshakes.new(server, true)

    # Untrusted L4 peer rejected.
    refute handshakes.start("192.0.2.99")
    assert_equal 1, server.counters.event("tls.proxy_v2_failed")

    # Two concurrent handshakes from the same trusted L4 proxy IP for different client IPs both succeed.
    assert handshakes.start("10.0.0.1")
    assert handshakes.admit_peer("203.0.113.1")
    assert handshakes.start("10.0.0.1")
    assert handshakes.admit_peer("203.0.113.2")

    # A second concurrent handshake for the same client IP is refused.
    assert handshakes.start("10.0.0.1")
    refute handshakes.admit_peer("203.0.113.1")
    assert_equal 1, server.counters.event("refused.handshake")
    handshakes.finish(nil)
    handshakes.finish("203.0.113.2")
    handshakes.finish("203.0.113.1")
  end

  def test_request_form_rejects_oversized_urlencoded_before_full_read
    reads = 0
    transport = Tana::Transport.new
    transport.define_singleton_method(:read) do
      reads += 1
      reads <= 10 ? ("a" * 400) : nil
    end
    fields = build_fields([
      [":method", "POST"],
      [":scheme", "http"],
      [":authority", "x"],
      [":path", "/"],
      ["content-type", "application/x-www-form-urlencoded"],
    ])

    # Known content-length > max_length rejects with 0 reads.
    req1 = Tana::Request.new(fields, Tana::Body.new(transport, 5000))
    assert_rule("QUERY-FORM-LENGTH") { req1.form(nil, 1000) }
    assert_equal 0, reads

    # Unknown length stops reading as soon as accumulated chunks pass max_length.
    req2 = Tana::Request.new(fields, Tana::Body.new(transport, -1))
    assert_rule("QUERY-FORM-LENGTH") { req2.form(nil, 1000) }
    assert_equal 3, reads
  end

  def test_rack_input_gets_is_linear_without_newlines
    chunks = Array.new(200) { "a" * 1024 }
    idx = 0
    body = Object.new
    body.define_singleton_method(:read) do
      return nil if idx >= chunks.length

      chunk = chunks[idx]
      idx += 1
      chunk
    end
    input = Tana::Rack::Input.new(body)
    t0 = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    line = input.gets
    elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - t0
    assert_equal 204_800, line.bytesize
    assert_operator elapsed, :<, 0.5
  end

  def test_websocket_ping_flood_respects_max_pending_bytes_in_enqueue_mode
    chunks = []
    20.times { chunks << masked_frame(Tana::WebSocket::PING, "p" * 100) }
    sent_count = 0
    transport = Tana::Transport.new
    transport.define_singleton_method(:read) { chunks.shift }
    transport.define_singleton_method(:wait) { |_sec| chunks.empty? ? 0 : 1 }
    transport.define_singleton_method(:wake) { nil }
    transport.define_singleton_method(:send_some) { |_bytes, _offset| sent_count }
    transport.define_singleton_method(:send_data) { |_bytes, _end_stream| nil }
    transport.define_singleton_method(:reset) { |_code| nil }

    ws = Tana::WebSocket::Connection.new(transport)
    ws.max_pending_bytes = 256
    assert ws.enqueue("hi")
    assert_nil ws.read
    assert_equal Tana::WebSocket::Connection::SLOW, ws.error
    assert_equal Tana::WebSocket::POLICY_VIOLATION, ws.close_code
    assert ws.closed?
  end

  def test_websocket_close_enforces_absolute_deadline_against_trickling_peer
    frames = 0
    text_frame = masked_frame(Tana::WebSocket::TEXT, "hi")
    transport = Tana::Transport.new
    transport.define_singleton_method(:read) do
      frames += 1
      text_frame
    end
    transport.define_singleton_method(:wait) do |sec|
      sleep([sec, 0.03].min)
      1
    end
    transport.define_singleton_method(:wake) { nil }
    transport.define_singleton_method(:send_some) { |bytes, offset| bytes.bytesize - offset }
    transport.define_singleton_method(:send_data) { |_bytes, _end_stream| nil }
    transport.define_singleton_method(:reset) { |_code| nil }

    ws = Tana::WebSocket::Connection.new(transport)
    ws.close_timeout = 0.08
    t0 = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    ws.close
    elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - t0
    assert ws.closed?
    assert_operator elapsed, :<, 0.5
    assert_operator frames, :>=, 1
  end

  def test_websocket_deflate_blocks_oversized_inflation_and_closes_cleanly
    deflate = Tana::WebSocket::Deflate.new(15, false)
    bomb = deflate.deflate("a" * 65_536)
    assert_rule("WEBSOCKET-MESSAGE-LENGTH") { deflate.inflate(bomb, 4096) }
    deflate.close
    deflate.close
  end

  def test_request_fields_rejects_delimiters_and_c1_controls_and_access_log_escapes
    # Delimiter characters in unknown header names are rejected.
    ["x(a)", "x/a", "x=a", "x;a", "x\"a"].each do |bad_name|
      fields = build_fields([
        [":method", "GET"],
        [":scheme", "http"],
        [":authority", "example.test"],
        [":path", "/"],
        [bad_name, "1"],
      ])
      assert_rule("REQUEST-FIELD-NAME") { Tana::HTTP2::RequestFields.check(fields) }
    end

    # C1 control characters in :path are rejected.
    ["/\x9b31m".b, "/a\x85b".b].each do |bad_path|
      fields = build_fields([
        [":method", "GET"],
        [":scheme", "http"],
        [":authority", "example.test"],
        [":path", bad_path],
      ])
      assert_rule("REQUEST-PATH-FORM") { Tana::HTTP2::RequestFields.check(fields) }
    end

    # RequestLog escapes non-ASCII and control bytes.
    host = Object.new
    host.extend(Tana::Server::RequestLog)
    assert_equal "/ok", host.send(:escape_log_token, "/ok")
    assert_equal "/caf\\xc3\\xa9\\x0a", host.send(:escape_log_token, "/caf\xc3\xa9\n".b)
  end

  def test_send_file_within_root_no_tilde_or_nul_and_empty_suffix_range_416
    Dir.mktmpdir do |dir|
      empty_path = File.join(dir, "empty.txt")
      File.write(empty_path, "")

      # Suffix range on 0-byte file must return 416, not 206 with 0--1/0.
      res = Tana::Testing.call(
        ->(req, response) { response.send_file(empty_path, request: req) },
        "GET",
        "/empty.txt",
        [["range", "bytes=-10"]],
      )
      assert_equal 416, res.status
      assert_equal "bytes */0", res["content-range"]

      # NUL byte raises SENDFILE-NOT-FILE instead of ArgumentError.
      assert_rule("SENDFILE-NOT-FILE") do
        Tana::Testing.call(->(_req, response) { response.send_file("empty.txt\0x", root: dir) }, "GET", "/")
      end

      # Leading ~ is not expanded to home directory.
      assert_raises(Errno::ENOENT) do
        Tana::Testing.call(->(_req, response) { response.send_file("~/.profile", root: "/") }, "GET", "/")
      end
    end
  end

  def test_reactor_http2_run_stream_cleans_up_when_ensure_flush_fails
    started = Queue.new
    release = Queue.new
    app = lambda do |_req, res|
      started << true
      release.pop(timeout: 2)
      res.deliver("ok")
    end
    config = Tana::Server::Config.new
    config.body_buffer_limit = 1024
    config.goaway_delay = 0.0
    config.drain_timeout = 1.0
    config.error_handler = ->(_err, _ctx) {}
    server = Tana::Server::Reactor.new(app, config)
    Dir.mktmpdir do |dir|
      path = File.join(dir, "h2-epipe.sock")
      server.listen_unix(path)
      server.start
      begin
        client = Tana::Client.unix(path, timeout: 2)
        client.start
        # Open stream without END_STREAM so ensure tries to reset + flush_output after client closes.
        client.send_headers(1, [[":method", "POST"], [":scheme", "http"], [":authority", "x"], [":path", "/"]], false)
        client.send_data(1, "x" * 2048, false)
        assert started.pop(timeout: 2)
        client.close
        release << true
        deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 2.0
        sleep(0.01) while server.counters.requests_active > 0 && Process.clock_gettime(Process::CLOCK_MONOTONIC) < deadline
        assert_equal 0, server.counters.requests_active
      ensure
        server.stop(1.0)
      end
    end
  end

  private

  def build_fields(pairs)
    block = Tana::HTTP2::HPACK::Block.new
    pairs.each { |name, value| block.add_strings(name, value) }
    Tana::Fields.new(block)
  end

  def wire_frame(type, flags, stream_id, payload)
    out = String.new(encoding: Encoding::BINARY)
    Frame.write_header(out, payload.bytesize, type, flags, stream_id)
    out << payload
    out
  end

  def encode_hpack_int(value, prefix_bits)
    max = (1 << prefix_bits) - 1
    return [value].pack("C") if value < max

    out = [max].pack("C")
    value -= max
    while value >= 128
      out << ((value & 0x7f) | 0x80)
      value >>= 7
    end
    out << value
  end

  def masked_frame(opcode, payload)
    mask = "\x12\x34\x56\x78".b
    out = String.new(encoding: Encoding::BINARY)
    out << (0x80 | opcode) << (0x80 | payload.bytesize) << mask
    payload.bytesize.times { |i| out << (payload.getbyte(i) ^ mask.getbyte(i & 3)) }
    out
  end
end
