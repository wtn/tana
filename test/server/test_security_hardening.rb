require "test_helper"
require "stringio"
require "tmpdir"
require "socket"
require "zlib"
require "tana/client"
require "tana/rack"
require "tana/send_file"
require "tana/server/control"
require "tana/server/deploy"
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
            # Send > 500 oversized Content-Length requests on one connection.
            510.times do |i|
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
      fake_ssl.define_singleton_method(:read_nonblock) { |_size, _buffer, exception: false| :wait_writable }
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
    config.stream_request_bodies = true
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

  def test_small_window_updates_do_not_extend_the_write_timeout_indefinitely
    [Tana::Server, Tana::Server::Reactor].each do |klass|
      config = Tana::Server::Config.new
      config.write_timeout = 0.15
      server = klass.new(->(_, response) { response.deliver("streaming") }, config)
      port = server.listen_tcp("127.0.0.1", 0)
      server.start
      begin
        client = Tana::Client.tcp("127.0.0.1", port, timeout: 2)
        client.start
        client.send_frame(Frame::SETTINGS, 0, 0, [Frame::SETTINGS_INITIAL_WINDOW_SIZE, 0].pack("nN"))
        client.send_headers(1, [[":method", "GET"], [":scheme", "http"], [":authority", "x"], [":path", "/"]], true)
        until client.read_frame == Frame::HEADERS
          client.handle
        end
        5.times do
          sleep 0.05
          client.send_frame(Frame::WINDOW_UPDATE, 0, 1, [1].pack("N"))
          break if client.read_frame == Frame::RST_STREAM
        end
        assert_equal Frame::RST_STREAM, client.frame_type
        assert_equal Frame::CANCEL, client.frame_payload.unpack1("N")
      ensure
        client&.close
        server.stop(1)
      end
    end
  end

  def test_unix_socket_permissions_and_query_default
    refute Tana::Server::Config.new.access_log_query
    Dir.mktmpdir do |dir|
      path = File.join(dir, "private")
      mask = File.umask
      socket = Tana::Server::Listener.bind_unix(path)
      assert_equal 0o600, File.stat(path).mode & 0o777
      assert_equal mask, File.umask
    ensure
      socket&.close
    end
  end

  def test_reactor_yields_during_continuously_ready_reads
    reactor = Tana::Server::Reactor.new(nil)
    turns = 0
    reactor.define_singleton_method(:yield_turn) { turns += 1 }
    io = Object.new
    io.define_singleton_method(:read_nonblock) { |_size, buffer, exception:| buffer.replace("data") }
    buffer = +""
    transport = Tana::Server::Reactor::HTTP1Transport.new(nil, io, reactor, buffer, +"")
    16.times do
      transport.wait(1)
      buffer.clear
    end
    assert_operator turns, :>, 0
    turns = 0
    parser = Tana::HTTP1::Request.new
    head = "POST / HTTP/1.1\r\nHost: localhost\r\nContent-Length: 64\r\n\r\n"
    transport.prepare(parser.parse_fields(head, head.bytesize, "http", 4096, ""), parser, 1)
    16.times { transport.send(:read_more_body) }
    assert_operator turns, :>, 0
  end

  def test_handshake_limit_groups_ipv6_peers_by_subnet
    server = Tana::Server.new(nil)
    server.config.max_handshakes_per_address = 1
    slots = Tana::Server::TLS::Handshakes.new(server, false)
    assert slots.start("2001:db8::1")
    refute slots.start("2001:db8::2")
    assert slots.start("2001:db8:1::1")
    slots.finish("2001:db8::1")
    assert slots.start("2001:db8::2")
  end

  def test_body_buffer_budget_is_shared_and_released
    [Tana::Server, Tana::Server::Reactor].each do |klass|
      config = Tana::Server::Config.new
      config.max_buffered_body_bytes_per_address = 0
      config.max_buffered_body_bytes = 1024
      server = klass.new(->(req, res) { res.deliver(req.body.read_all) }, config)
      port = server.listen_tcp("127.0.0.1", 0)
      server.start
      begin
        one, two = Array.new(2) do
          client = Tana::Client.tcp("127.0.0.1", port)
          client.start
          client
        end
        one.send_headers(1, [[":method", "POST"], [":scheme", "http"], [":authority", "x"], [":path", "/"]], false)
        one.send_data(1, "a" * 800, false)
        assert_equal 200, one.request("GET", "/").status
        assert_equal 864, server.stats["body_buffered_bytes"]
        assert_equal Frame::CANCEL, two.request("POST", "/", [], "b" * 800).reset_code
        assert_equal 1, server.counters.event("limit.body_buffer")
        one.send_frame(Frame::RST_STREAM, 0, 1, [Frame::CANCEL].pack("N"))
        assert_equal 200, one.request("GET", "/").status
        assert_equal 0, server.stats["body_buffered_bytes"]
        assert_equal "c" * 800, two.request("POST", "/", [], "c" * 800).body
      ensure
        one&.close
        two&.close
        server.stop(1)
      end
    end
  end

  def test_reactor_yields_between_http2_reads
    reactor = Tana::Server::Reactor.new(nil)
    turns = 0
    reactor.define_singleton_method(:yield_turn) { turns += 1 }
    io = Object.new
    io.define_singleton_method(:close) {}
    io.define_singleton_method(:write_nonblock) { |bytes, exception:| bytes.bytesize }
    frames = [wire_frame(Frame::SETTINGS, 0, 0, "")] + [wire_frame(0xff, 0, 0, "")] * 12
    io.define_singleton_method(:read_nonblock) do |_size, buffer, exception:|
      frame = frames.shift
      buffer.replace(frame) if frame
    end
    session = Tana::Server::Reactor::HTTP2Session.new(reactor, io, nil, "http", 1, Frame::PREFACE)
    session.run
    assert_empty frames
    assert_operator turns, :>, 0
  end

  def test_metrics_require_a_local_peer
    assert Tana::Server::Metrics.local?(nil)
    assert Tana::Server::Metrics.local?("127.0.0.1")
    assert Tana::Server::Metrics.local?("::1")
    refute Tana::Server::Metrics.local?("192.0.2.1")

    config = Tana::Server::Config.new
    config.metrics_path = "/metrics"
    base = [[":method", "GET"], [":scheme", "http"], [":authority", "localhost"], [":path", "/metrics"]]
    assert Tana::Server::Metrics.enabled?(config, "127.0.0.1", false, build_fields(base))
    [
      ["forwarded", "for=203.0.113.5"],
      ["x-forwarded-for", "203.0.113.5"],
      ["x-forwarded-port", "443"],
      ["x-forwarded-custom", "yes"],
      ["x-forwarded-host", "public.example"],
      ["x-forwarded-proto", "https"],
    ].each do |header|
      refute Tana::Server::Metrics.enabled?(config, "127.0.0.1", false, build_fields(base + [header])),
        "metrics must refuse local peer sending #{header[0]}"
    end
  end

  def test_http1_body_buffer_budget_is_shared_and_released
    [Tana::Server, Tana::Server::Reactor].each do |klass|
      config = Tana::Server::Config.new
      config.body_buffer_limit = 1024
      config.max_buffered_body_bytes = 1024
      config.goaway_delay = 0.0
      config.drain_timeout = 1.0
      server = klass.new(->(req, res) { res.deliver(req.body.read_all) }, config)
      Tana::Server::HTTP1.enable(server) if klass == Tana::Server
      port = server.listen_tcp("127.0.0.1", 0)
      server.start
      begin
        one = TCPSocket.new("127.0.0.1", port)
        one.write("POST / HTTP/1.1\r\nHost: x\r\nContent-Length: 900\r\n\r\n#{"a" * 800}")
        deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 2.0
        sleep(0.01) while server.stats["body_buffered_bytes"] < 800 && Process.clock_gettime(Process::CLOCK_MONOTONIC) < deadline
        assert_equal 800, server.stats["body_buffered_bytes"], "#{klass}: HTTP/1 prebuffer must charge body_budget"

        # A second HTTP/1 upload that would push past max_buffered_body_bytes gets 503.
        two = TCPSocket.new("127.0.0.1", port)
        two.timeout = 2.0
        two.write("POST / HTTP/1.1\r\nHost: x\r\nContent-Length: 800\r\nConnection: close\r\n\r\n#{"b" * 800}")
        assert_includes two.read, "HTTP/1.1 503"
        two.close
        assert_equal 1, server.counters.event("limit.body_buffer")

        # Closing the first connection releases the budget back to 0.
        one.close
        deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 2.0
        sleep(0.01) while server.stats["body_buffered_bytes"] > 0 && Process.clock_gettime(Process::CLOCK_MONOTONIC) < deadline
        assert_equal 0, server.stats["body_buffered_bytes"]

        # Subsequent chunked upload within budget succeeds and releases cleanly.
        three = TCPSocket.new("127.0.0.1", port)
        three.timeout = 2.0
        three.write("POST / HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n320\r\n#{"c" * 800}\r\n0\r\n\r\n")
        reply = three.read
        three.close
        assert_includes reply, "HTTP/1.1 200 OK"
        assert_equal "c" * 800, reply.split("\r\n\r\n", 2).last
        assert_equal 0, server.stats["body_buffered_bytes"]
      ensure
        one&.close rescue nil
        two&.close rescue nil
        three&.close rescue nil
        server.stop(1.0)
      end
    end
  end

  def test_slow_uploads_spool_before_taking_app_threads_on_http1_and_http2
    config = Tana::Server::Config.new
    config.max_threads = 2
    config.max_queue = 2
    config.queue_timeout = 0.5
    config.body_buffer_limit = 1024
    config.max_spooled_body_bytes = 65_536
    config.stuck_after = 0.2
    config.min_body_rate = 0
    config.idle_timeout = 10.0
    config.goaway_delay = 0.0
    config.drain_timeout = 1.0
    server = Tana::Server.new(->(req, res) { res.deliver("#{req.body.length}:#{req.body.read_all.bytesize}") }, config)
    Tana::Server::HTTP1.enable(server)
    port = server.listen_tcp("127.0.0.1", 0)
    server.start
    begin
      # Open 2 slow HTTP/1 uploads past body_buffer_limit (== max_threads), with non-UTF-8 binary bytes.
      h1_chunk = ("\xff\xfe\xc3\xa9".b * 512)
      h2_chunk = ("\x80\x81\xc3\xa9".b * 512)
      h1_sockets = Array.new(2) do
        sock = TCPSocket.new("127.0.0.1", port)
        sock.timeout = 2.0
        sock.write("POST /up HTTP/1.1\r\nHost: x\r\nContent-Length: 4096\r\nConnection: close\r\n\r\n#{h1_chunk}")
        sock
      end
      # Open 2 slow HTTP/2 uploads past body_buffer_limit.
      h2_client = Tana::Client.tcp("127.0.0.1", port, timeout: 2.0)
      h2_client.start
      [1, 3].each do |sid|
        h2_client.send_headers(sid, [[":method", "POST"], [":scheme", "http"], [":authority", "x"], [":path", "/up"], ["content-length", "4096"]], false)
        h2_client.send_data(sid, h2_chunk, false)
      end

      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 2.0
      sleep(0.01) while server.stats["body_spooled_bytes"] < 8192 && Process.clock_gettime(Process::CLOCK_MONOTONIC) < deadline
      assert_equal 8192, server.stats["body_spooled_bytes"]
      assert_equal 0, server.stats["body_buffered_bytes"]

      # Even past stuck_after, zero app threads are held and server stays healthy.
      sleep 0.25
      assert_equal 0, server.pool.busy
      assert server.healthy?

      # Concurrent requests over both HTTP/1 and HTTP/2 succeed immediately.
      probe_h2 = h2_client.request("GET", "/probe")
      assert_equal [200, "0:0"], [probe_h2.status, probe_h2.body]
      probe_h1 = TCPSocket.new("127.0.0.1", port)
      probe_h1.timeout = 2.0
      probe_h1.write("GET /probe HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n")
      assert_includes probe_h1.read, "HTTP/1.1 200 OK"
      probe_h1.close

      # Finishing the slow uploads delivers the full body and frees spool budget.
      h1_sockets.each do |sock|
        sock.write("x" * 2048)
        raw = sock.read
        assert_includes raw, "HTTP/1.1 200 OK"
        assert_equal "4096:4096", raw.split("\r\n\r\n", 2).last
        sock.close
      end
      [1, 3].each do |sid|
        h2_client.send_data(sid, "y" * 2048, true)
        reply = Tana::Client::Response.new
        h2_client.send(:read_response, sid, reply)
        assert_equal [200, "4096:4096"], [reply.status, reply.body]
      end

      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 2.0
      sleep(0.01) while server.stats["body_spooled_bytes"] > 0 && Process.clock_gettime(Process::CLOCK_MONOTONIC) < deadline
      assert_equal 0, server.stats["body_spooled_bytes"]
    ensure
      h1_sockets&.each { |s| s.close rescue nil }
      probe_h1&.close rescue nil
      h2_client&.close rescue nil
      server.stop(1.0)
    end
  end

  def test_body_spool_budget_refuses_and_releases_on_http1_and_http2
    [Tana::Server, Tana::Server::Reactor].each do |klass|
      config = Tana::Server::Config.new
      config.body_buffer_limit = 512
      config.max_spooled_body_bytes = 2048
      config.goaway_delay = 0.0
      config.drain_timeout = 1.0
      server = klass.new(->(req, res) { res.deliver(req.body.read_all.bytesize.to_s) }, config)
      Tana::Server::HTTP1.enable(server) if klass == Tana::Server
      port = server.listen_tcp("127.0.0.1", 0)
      server.start
      begin
        # HTTP/2 exceeding spool budget gets 503 and releases budget.
        h2 = Tana::Client.tcp("127.0.0.1", port, timeout: 2.0)
        h2.start
        over_h2 = h2.request("POST", "/", [], "a" * 3000)
        assert_equal 503, over_h2.status, "#{klass}: expected 503 on HTTP/2 spool overflow"
        assert_equal 0, server.stats["body_spooled_bytes"]
        ok_h2 = h2.request("POST", "/", [], "b" * 1500)
        assert_equal [200, "1500"], [ok_h2.status, ok_h2.body]
        assert_equal 0, server.stats["body_spooled_bytes"]
        h2.close

        # HTTP/1 exceeding spool budget gets 503 and releases budget.
        s1 = TCPSocket.new("127.0.0.1", port)
        s1.timeout = 2.0
        s1.write("POST / HTTP/1.1\r\nHost: x\r\nContent-Length: 3000\r\nConnection: close\r\n\r\n#{"a" * 3000}")
        assert_includes s1.read, "HTTP/1.1 503"
        s1.close
        assert_equal 0, server.stats["body_spooled_bytes"]

        s2 = TCPSocket.new("127.0.0.1", port)
        s2.timeout = 2.0
        s2.write("POST / HTTP/1.1\r\nHost: x\r\nContent-Length: 1500\r\nConnection: close\r\n\r\n#{"b" * 1500}")
        raw = s2.read
        s2.close
        assert_includes raw, "HTTP/1.1 200 OK"
        assert_equal "1500", raw.split("\r\n\r\n", 2).last
        assert_equal 0, server.stats["body_spooled_bytes"]
        assert_equal 2, server.counters.event("limit.body_spool")
      ensure
        h2&.close rescue nil
        s1&.close rescue nil
        s2&.close rescue nil
        server.stop(1.0)
      end
    end
  end

  def test_tls_control_records_do_not_bypass_http2_read_deadlines
    make_io = lambda do
      io = Object.new
      io.define_singleton_method(:read_nonblock) { |_size, _buf, exception:| :wait_readable }
      io.define_singleton_method(:wait_readable) do |timeout = nil|
        sleep(timeout && timeout < 0.01 ? timeout : 0.01)
        self
      end
      io.define_singleton_method(:write_nonblock) { |bytes, exception:| bytes.bytesize }
      io.define_singleton_method(:write) { |bytes| bytes.bytesize }
      io.define_singleton_method(:close_write) {}
      io.define_singleton_method(:close) {}
      io
    end

    config = Tana::Server::Config.new
    config.preface_timeout = 0.05
    config.linger_timeout = 0.01
    server = Tana::Server.new(nil, config)
    session = Tana::Server::Session.new(make_io.call, server, "127.0.0.1", 1, "https")
    session.instance_variable_get(:@engine).start(Process.clock_gettime(Process::CLOCK_MONOTONIC))
    assert_nil session.read_loop
    assert_equal 1, server.counters.event("timeout.preface")

    reactor_config = Tana::Server::Config.new
    reactor_config.preface_timeout = 0.05
    reactor_config.linger_timeout = 0.01
    reactor = Tana::Server::Reactor.new(nil, reactor_config)
    reactor_session = Tana::Server::Reactor::HTTP2Session.new(reactor, make_io.call, "127.0.0.1", "https", 1, "".b)
    reactor_session.run
    assert_equal 1, reactor.counters.event("timeout.preface")
  end

  def test_tls_control_records_do_not_bypass_http1_body_idle_timeout
    config = Tana::Server::Config.new
    config.min_body_rate = 0
    config.idle_timeout = 0.05
    server = Tana::Server.new(nil, config)

    io = Object.new
    io.define_singleton_method(:read_nonblock) { |_size, _buf, exception:| :wait_readable }
    io.define_singleton_method(:wait_readable) do |timeout = nil|
      sleep(timeout && timeout < 0.01 ? timeout : 0.01)
      self
    end
    io.define_singleton_method(:close) {}

    conn = Object.new
    conn.define_singleton_method(:id) { 1 }
    conn.define_singleton_method(:closing?) { false }

    transport = Tana::Server::HTTP1::Transport.new(conn, io, server, "".b, String.new(encoding: Encoding::BINARY, capacity: 16))
    parser = Tana::HTTP1::Request.new
    raw = "POST / HTTP/1.1\r\nHost: example.com\r\nContent-Length: 10\r\n\r\n"
    parser.parse(raw, raw.bytesize, "https")
    transport.prepare(Tana::Fields.new(parser.block), parser, 1)

    err = assert_raises(Tana::Error) { transport.read }
    assert_equal "TIMEOUT-BODY", err.rule
  end

  def test_error_logs_escape_control_characters_and_invalid_utf8
    raw = "bad\r\nline\t\x00\x1b[31m\x7f\xc2\x85caf\xc3\xa9\xff".b
    escaped = Tana::Server::RequestLog.escape_log_line(raw)
    assert_equal "bad\\r\\nline\\t\\x00\\x1b[31m\\x7f\\xc2\\x85café\\xff", escaped
    refute_includes escaped, "\n"
    refute_includes escaped, "\r"
    refute_includes escaped, "\x1b"

    err = RuntimeError.new("boom\r\ninjected\x1b[0m")
    out = StringIO.new
    old_stderr = $stderr
    begin
      $stderr = out
      Tana::Server.new(nil).error(err, "ctx\n1")
      Tana::Server::Reactor.new(nil).error(err, "ctx\r2")
    ensure
      $stderr = old_stderr
    end
    lines = out.string.lines
    assert_equal 2, lines.length
    assert_equal "tana: ctx\\n1: RuntimeError: boom\\r\\ninjected\\x1b[0m\n", lines[0]
    assert_equal "tana: ctx\\r2: RuntimeError: boom\\r\\ninjected\\x1b[0m\n", lines[1]

    rack_errors = StringIO.new
    adapter = Tana::Rack::Adapter.new(->(_env) { raise err }, errors: rack_errors)
    transport = Tana::Testing::Transport.new
    fields = build_fields([[":method", "GET"], [":scheme", "http"], [":authority", "example.com"], [":path", "/"]])
    request = Tana::Request.new(fields, Tana::Body.new(transport, 0))
    response = Tana::Response.new(transport, false)
    adapter.call(request, response)
    first_line = rack_errors.string.lines.first
    assert_equal "RuntimeError: boom\\r\\ninjected\\x1b[0m\n", first_line
  end

  def test_http_redirect_and_control_accept_loops_back_off_on_emfile
    make_emfile_socket = lambda do |counter|
      sock = Object.new
      closed = false
      sock.define_singleton_method(:closed?) { closed }
      sock.define_singleton_method(:close) { closed = true }
      sock.define_singleton_method(:local_address) { Struct.new(:ip_port).new(80) }
      sock.define_singleton_method(:accept) do
        raise IOError, "closed" if closed

        counter[0] += 1
        raise Errno::EMFILE
      end
      sock
    end

    redirect_calls = [0]
    redirect = Tana::Server::Deploy::HTTPRedirect.new(nil, 0, socket: make_emfile_socket.call(redirect_calls))
    redirect.start
    sleep(0.16)
    redirect.stop
    assert_operator redirect_calls[0], :>=, 1
    assert_operator redirect_calls[0], :<=, 10

    control_calls = [0]
    control = Tana::Server::Control.new(File.join(Dir.tmpdir, "tana-ctl-emfile-test.sock"))
    control.instance_variable_set(:@socket, make_emfile_socket.call(control_calls))
    thread = Thread.new { control.send(:accept_loop) }
    sleep(0.16)
    control.instance_variable_set(:@stopping, true)
    control.instance_variable_get(:@socket).close
    thread.join(1.0)
    assert_operator control_calls[0], :>=, 1
    assert_operator control_calls[0], :<=, 10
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
