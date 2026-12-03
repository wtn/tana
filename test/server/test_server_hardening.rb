require "support/server_helper"
require "stringio"
require "tmpdir"
require "tana/client"
require "tana/http2/frame"
require "tana/http2/hpack/encoder"
require "tana/rack"
require "tana/server/access_log"
require "tana/testing/transport"

# Black-box hardening, isolation, streaming timeliness, fragmentation,
# backpressure, cancellation, and stats tests inspired by rack-proof and
# puma/puma#4395.
class TestServerHardening < Minitest::Test
  include TanaTest
  include ServerTest

  def test_rack_length_mismatch_before_and_after_headers
    app = lambda do |env|
      case env["PATH_INFO"]
      when "/short-array"
        [200, { "content-type" => "text/plain", "content-length" => "10" }, ["hello"]]
      when "/long-array"
        [200, { "content-type" => "text/plain", "content-length" => "5" }, ["helloworld"]]
      when "/short-enum"
        body = Object.new
        body.define_singleton_method(:each) { |&b| b.call("hello") }
        [200, { "content-type" => "text/plain", "content-length" => "10" }, body]
      when "/long-enum"
        body = Object.new
        body.define_singleton_method(:each) { |&b| b.call("hello"); b.call("world") }
        [200, { "content-type" => "text/plain", "content-length" => "5" }, body]
      when "/head"
        [200, { "content-type" => "text/plain", "content-length" => "5" }, []]
      else
        [200, { "content-type" => "text/plain", "content-length" => "2" }, ["ok"]]
      end
    end
    start_server(Tana::Rack::Adapter.new(app, errors: StringIO.new))
    one = client

    %w[/short-array /long-array /short-enum /long-enum].each do |path|
      bad = one.request("GET", path)
      if path == "/long-array"
        assert_equal [500, "", -1], [bad.status, bad.body, bad.reset_code]
      else
        assert_operator bad.reset_code, :>=, 0, "#{path}: expected stream reset"
      end

      good = one.request("GET", "/ok")
      assert_equal [200, "ok"], [good.status, good.body], "#{path}: connection must stay healthy"
    end

    head = one.request("HEAD", "/head")
    assert_equal [200, ""], [head.status, head.body]
    assert_equal "5", head.fields["content-length"]
  end

  def test_request_control_octets_rejected_and_htab_allowed
    app = lambda do |request, response|
      response["content-type"] = "text/plain"
      response.deliver("#{request.path}|#{request["x-val"]}")
    end
    start_server(app)
    one = client

    # Contemporary clients may send HTAB inside a header value.
    ok = one.request("GET", "/good", [["x-val", "a\tb"]])
    assert_equal [200, "/good|a\tb"], [ok.status, ok.body]

    # Control octets in header values must be refused.
    ["a\x01b", "a\x0bb", "a\x1bb", "a\x7fb"].each do |value|
      res = one.request("GET", "/good", [["x-val", value]])
      assert_equal 400, res.status, "value #{value.inspect} must be refused"
      assert_equal "REQUEST-FIELD-VALUE\n", res.body
    end

    # Control octets in :path are rejected by value check; spaces/HTAB by path check.
    ["/a\x01b", "/a\x1bb", "/a\x7fb"].each do |path|
      res = one.request("GET", path)
      assert_equal 400, res.status, "path #{path.inspect} must be refused"
      assert_equal "REQUEST-FIELD-VALUE\n", res.body
    end
    ["/a b", "/a\x09b"].each do |path|
      res = one.request("GET", path)
      assert_equal 400, res.status, "path #{path.inspect} must be refused"
      assert_equal "REQUEST-PATH-FORM\n", res.body
    end
  end

  def test_cancelled_queued_request_does_not_invoke_app
    gate = Queue.new
    entered = Queue.new
    called = []
    mutex = Mutex.new
    app = lambda do |request, response|
      path = request.path
      mutex.synchronize { called << path }
      if path == "/hold"
        entered << true
        gate.pop
      end
      response.deliver("ok")
    end
    start_server(app) do |config|
      config.max_threads = 1
      config.max_queue = 4
    end

    c1 = client
    c2 = client
    # First request occupies the sole worker thread.
    t1 = Thread.new { c1.request("GET", "/hold") }
    entered.pop

    # Second request is queued in Pool, then reset before the worker is free.
    c2.send_headers(1, request_pairs("GET", "/cancelled"), true)
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 2.0
    sleep 0.01 until @server.pool.queued == 1 || Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
    assert_equal 1, @server.pool.queued

    c2.send_frame(Tana::HTTP2::Frame::RST_STREAM, 0, 1, [Tana::HTTP2::Frame::CANCEL].pack("N"))
    sleep 0.05

    # Release worker 1 and send a probe request to prove the queue drained.
    gate << true
    r1 = t1.value
    assert_equal [200, "ok"], [r1.status, r1.body]

    r3 = c1.request("GET", "/after")
    assert_equal [200, "ok"], [r3.status, r3.body]

    assert_equal ["/hold", "/after"], called
  end

  def test_concurrent_connection_isolation
    app = lambda do |request, response|
      body = request.body.read
      token = request["x-token"]
      sleep 0.002
      response["x-echo"] = token
      response.deliver("#{request.path}|#{token}|#{body}")
    end
    start_server(app) { |config| config.max_threads = 16 }

    threads = Array.new(12) do |c|
      Thread.new do
        one = Tana::Client.unix(@path, timeout: 5.0)
        one.start
        begin
          5.times do |r|
            token = "conn#{c}-req#{r}-#{"t" * 20}"
            path = "/iso/#{c}/#{r}"
            payload = "body-#{token}"
            res = one.request("POST", path, [["x-token", token]], payload)

            assert_equal 200, res.status
            assert_equal token, res.fields["x-echo"]
            assert_equal "#{path}|#{token}|#{payload}", res.body
          end
        ensure
          one.close
        end
      end
    end
    threads.each(&:join)
  end

  def test_streaming_and_early_hints_timeliness
    chunk2_gate = Queue.new
    app = lambda do |env|
      case env["PATH_INFO"]
      when "/enum"
        env["rack.early_hints"].call("link" => "</app.css>; rel=preload")
        body = Object.new
        body.define_singleton_method(:each) do |&block|
          block.call("chunk-one")
          chunk2_gate.pop
          block.call("chunk-two")
        end
        [200, { "content-type" => "text/event-stream" }, body]
      when "/stream"
        body = lambda do |stream|
          stream.write("stream-one")
          chunk2_gate.pop
          stream.write("stream-two")
          stream.close
        end
        [200, { "content-type" => "text/event-stream" }, body]
      end
    end
    start_server(Tana::Rack::Adapter.new(app, errors: StringIO.new))
    one = client

    # Enumerable body + 103 Early Hints: 103 and chunk-one must arrive before chunk2_gate is released.
    one.send_headers(1, request_pairs("GET", "/enum"), true)
    res1 = Tana::Client::Response.new
    saw_103 = false
    saw_link = nil
    until res1.body.include?("chunk-one")
      refute one.send(:read_stream_frame, 1, res1), "stream ended before chunk-one"
      if res1.status == 103
        saw_103 = true
        saw_link = res1.fields["link"]
      end
    end
    assert saw_103, "expected 103 Early Hints before final head"
    assert_equal "</app.css>; rel=preload", saw_link
    assert_equal 200, res1.status
    chunk2_gate << true
    one.send(:read_response, 1, res1)
    assert_equal "chunk-onechunk-two", res1.body

    # Streaming body: stream-one must arrive before chunk2_gate is released.
    one.send_headers(3, request_pairs("GET", "/stream"), true)
    res2 = Tana::Client::Response.new
    until res2.body.include?("stream-one")
      refute one.send(:read_stream_frame, 3, res2), "stream ended before stream-one"
    end
    assert_equal 200, res2.status
    chunk2_gate << true
    one.send(:read_response, 3, res2)
    assert_equal "stream-onestream-two", res2.body
  end

  def test_one_byte_fragmentation
    app = lambda do |request, response|
      body = request.body.read_all
      trailer = request.trailers ? request.trailers["x-trailer"] : nil
      response["content-type"] = "text/plain"
      response.deliver("#{request.path}|#{request["x-frag"]}|#{body}|#{trailer}")
    end
    start_server(app)

    socket = UNIXSocket.new(@path)
    begin
      encoder = Tana::HTTP2::HPACK::Encoder.new
      head_block = "".b
      encoder.start(head_block)
      [[":method", "POST"], [":scheme", "http"], [":path", "/frag"], [":authority", "example.test"], ["x-frag", "yes"]].each do |k, v|
        encoder.field(head_block, k, v)
      end
      trailer_block = "".b
      encoder.start(trailer_block)
      encoder.field(trailer_block, "x-trailer", "done")

      wire = "".b
      wire << Tana::HTTP2::Frame::PREFACE
      Tana::HTTP2::Frame.write_header(wire, 0, Tana::HTTP2::Frame::SETTINGS, 0, 0)
      Tana::HTTP2::Frame.write_headers(wire, 1, head_block, false, 16_384)
      Tana::HTTP2::Frame.write_data(wire, 1, "hello", 0, 5, false)
      Tana::HTTP2::Frame.write_headers(wire, 1, trailer_block, true, 16_384)

      # Write every byte individually to stress frame/header/DATA reassembly.
      wire.bytesize.times { |i| socket.write(wire.byteslice(i, 1)) }

      buf = "".b
      pos = 0
      received_body = "".b
      ended = false
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 5.0
      until ended
        raise "timed out waiting for fragmented response" if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline

        size = Tana::HTTP2::Frame.size(buf, pos, 16_384)
        if size == 0
          raise "EOF before response" unless socket.wait_readable(1.0)

          buf << socket.readpartial(4096)
          next
        end
        type = Tana::HTTP2::Frame.type(buf, pos)
        flags = Tana::HTTP2::Frame.flags(buf, pos)
        sid = Tana::HTTP2::Frame.stream_id(buf, pos)
        if sid == 1 && type == Tana::HTTP2::Frame::DATA
          off = Tana::HTTP2::Frame.content_offset(buf, pos)
          len = Tana::HTTP2::Frame.content_length(buf, pos)
          received_body << buf.byteslice(off, len)
          ended = (flags & Tana::HTTP2::Frame::FLAG_END_STREAM) != 0
        elsif type == Tana::HTTP2::Frame::SETTINGS && (flags & Tana::HTTP2::Frame::FLAG_ACK) == 0
          ack = "".b
          Tana::HTTP2::Frame.write_settings_ack(ack)
          socket.write(ack)
        end
        pos += size
      end

      assert_equal "/frag|yes|hello|done", received_body
    ensure
      socket.close
    end
  end

  def test_throttled_large_download_stays_bounded
    chunks_written = 0
    chunk = ("a" * 16_384).b.freeze
    app = lambda do |_request, response|
      response["content-type"] = "application/octet-stream"
      128.times do
        response.write(chunk)
        chunks_written += 1
      end
      response.finish
    end
    start_server(app) do |config|
      config.stream_output_budget = 65_536
    end

    # Small HTTP/2 receive window (64 KB) forces server backpressure instead
    # of buffering all 2 MB in RAM.
    one = Tana::Client.unix(@path, timeout: 10.0)
    @clients << one
    one.start(65_536)
    one.send_headers(1, request_pairs("GET", "/big"), true)

    sleep 0.05
    assert_operator chunks_written, :<, 32, "server buffered too far ahead of flow control (#{chunks_written} chunks)"

    res = Tana::Client::Response.new
    one.send(:read_response, 1, res)
    assert_equal 200, res.status
    assert_equal 128 * 16_384, res.body.bytesize
    assert_equal 128, chunks_written
  end

  def test_cancelled_slow_upload_leaks_no_tempfiles
    app = lambda do |env|
      [200, {}, [env["rack.input"].read]]
    end
    before = Dir.glob(File.join(Dir.tmpdir, "tana-rack-input*")).length
    start_server(Tana::Rack::Adapter.new(app, errors: StringIO.new)) do |config|
      config.body_buffer_limit = 4096
      config.stream_request_bodies = true
    end

    one = client
    one.send_headers(1, request_pairs("POST", "/upload"), false)
    # Exceed body_buffer_limit so Rack::Adapter#spill opens a Tempfile.
    one.send_data(1, "x" * 8192, false)
    sleep 0.05
    one.send_frame(Tana::HTTP2::Frame::RST_STREAM, 0, 1, [Tana::HTTP2::Frame::CANCEL].pack("N"))
    sleep 0.1

    after = Dir.glob(File.join(Dir.tmpdir, "tana-rack-input*")).length
    assert_equal before, after, "Tempfile leaked after cancelled streaming upload"
  end

  def test_striped_counters_concurrent_updates
    counters = Tana::Server::Counters.new
    threads = Array.new(20) do |id|
      Thread.new do
        25.times do
          counters.request_started("dispatch.reader", id)
          counters.count("custom", id)
          counters.request_finished(id)
        end
      end
    end
    threads.each(&:join)

    assert_equal 0, counters.requests_active
    assert_equal 500, counters.requests_total
    assert_equal 500, counters.event("dispatch.reader")
    assert_equal 500, counters.event("custom")
    assert_equal "tana: connections 0/0 requests 0/500", counters.title
  end

  def test_server_stats_and_queue_time
    gate = Queue.new
    entered = Queue.new
    log_io = StringIO.new
    app = lambda do |request, response|
      if request.path == "/hold"
        entered << true
        gate.pop
      end
      response.deliver("ok")
    end
    start_server(app) do |config|
      config.max_threads = 1
      config.access_log = Tana::Server::AccessLog.new(log_io)
    end

    c1 = client
    c2 = client
    t1 = Thread.new { c1.request("GET", "/hold") }
    entered.pop
    t2 = Thread.new { c2.request("GET", "/queued") }
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 2.0
    sleep 0.01 until @server.pool.queued == 1 || Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
    sleep 0.04

    snap = @server.stats
    assert_equal 2, snap["connections_active"]
    assert_equal 1, snap["max_threads"]
    assert_equal 1, snap["pool_busy"]
    assert_equal 1, snap["pool_queued"]

    gate << true
    assert_equal 200, t1.value.status
    assert_equal 200, t2.value.status

    @server.config.access_log.close
    queued_line = log_io.string.lines.find { |l| l.include?("GET /queued") }
    assert queued_line, "missing /queued access log line"
    queue_time = queued_line[/queue=(\S+)/, 1].to_f
    assert_operator queue_time, :>=, 0.03, "expected queue wait >= 0.03s, got #{queued_line}"
  end

  def test_expect_100_continue
    app = lambda do |request, response|
      response.deliver(request.body.read_all)
    end
    start_server(app) { |config| config.max_body_size = 32 }
    one = client

    # Client holds the body until 100 Continue arrives (case-insensitive token).
    headers = request_pairs("POST", "/echo") + [["expect", "100-Continue"], ["content-length", "5"]]
    one.send_headers(1, headers, false)
    res1 = Tana::Client::Response.new
    until res1.status > 0
      refute one.send(:read_stream_frame, 1, res1)
    end
    assert_equal 100, res1.status
    one.send_data(1, "hello", true)
    one.send(:read_response, 1, res1)
    assert_equal [200, "hello"], [res1.status, res1.body]

    # Oversized content-length gets 413 immediately without 100 Continue.
    big = request_pairs("POST", "/echo") + [["expect", "100-continue"], ["content-length", "64"]]
    one.send_headers(3, big, false)
    res2 = Tana::Client::Response.new
    done = false
    until res2.status > 0
      done = one.send(:read_stream_frame, 3, res2)
      break if done
    end
    assert_equal 413, res2.status
    one.send(:read_response, 3, res2) unless done

    # Request that already ended on HEADERS does not receive 100 Continue.
    ended = request_pairs("GET", "/echo") + [["expect", "100-continue"]]
    one.send_headers(5, ended, true)
    res3 = Tana::Client::Response.new
    done = false
    until res3.status > 0
      done = one.send(:read_stream_frame, 5, res3)
      break if done
    end
    assert_equal 200, res3.status
    one.send(:read_response, 5, res3) unless done
  end

  private

  def request_pairs(method, path)
    [[":method", method], [":scheme", "http"], [":path", path], [":authority", "example.test"]]
  end
end
