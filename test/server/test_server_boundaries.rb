require "test_helper"
require "tana/server/reactor"
require "tana/client"
require "tmpdir"

class TestServerBoundaries < Minitest::Test
  class Log < Queue
    alias log push
  end

  def with_servers(disk: 268_435_456)
    [Tana::Server, Tana::Server::Reactor].each do |klass|
      config = Tana::Server::Config.new
      config.health_path = "/up"
      config.body_buffer_limit = 3
      config.max_spooled_body_bytes = disk
      config.body_rate_period = 0.1
      config.min_body_rate = 100
      config.access_log = Log.new
      config.error_handler = ->(_, _) {}
      started = Queue.new
      app = lambda do |request, response|
        case request.path
        when "/bad" then raise Tana::Error.new("QUERY-TEST", "bad")
        when "/charset" then raise Tana::Error.new("REQUEST-CHARSET", "charset")
        when "/fail" then raise "failed"
        when "/cancel"
          started << true
          deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 1
          sleep(0.005) until response.cancelled? || Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline
          response.deliver("late")
        when "/stream" then response.write("chunk")
        when "/echo"
          started << true
          response.deliver(request.body.read_all)
        else
          response.deliver(request.request_method)
        end
      end
      server = klass.new(app, config)
      Tana::Server::HTTP1.enable(server) if klass == Tana::Server
      Dir.mktmpdir do |dir|
        path = File.join(dir, "http.sock")
        server.listen_unix(path)
        server.start
        begin
          yield path, server, started
        ensure
          server.stop(1.0)
        end
      end
    end
  end

  def http1(path)
    UNIXSocket.open(path) do |socket|
      socket.timeout = 2
      yield socket
    end
  end

  def test_health_closes_with_unread_body
    with_servers do |path, server, _|
      ["Content-Length: 3\r\n\r\nabc", "Transfer-Encoding: chunked\r\n\r\n3\r\nabc\r\n0\r\n\r\n"].each do |body|
        http1(path) do |s|
          s.write("GET /up HTTP/1.1\r\nHost: x\r\n#{body}GET / HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n")
          raw = s.read
          assert_includes raw, "connection: close"
          assert_equal "ok\n", raw.split("\r\n\r\n", 2).last
          assert_equal 0, server.counters.requests_total
        end
      end
    end
  end

  def test_head_error_has_no_body_before_next_response
    with_servers do |path, _, _|
      http1(path) do |s|
        s.write("HEAD /bad HTTP/1.1\r\nHost: x\r\n\r\nGET / HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n")
        assert_includes s.gets("\r\n\r\n"), "400 Bad Request"
        assert_equal "HTTP/1.1 200 OK\r\n", s.gets
      end
    end
  end

  def test_head_health_rejects_oversized_body
    with_servers do |path, server, _|
      http1(path) do |s|
        s.write("HEAD /up HTTP/1.1\r\nHost: x\r\nContent-Length: #{server.config.max_body_size + 1}\r\n\r\n")
        assert_includes s.gets("\r\n\r\n"), "413"
        assert_empty s.read
      end
    end
  end

  def test_head_rejected_while_reading_headers_has_no_body
    with_servers do |path, server, _|
      http1(path) do |s|
        s.write("HEAD / HTTP/1.1\r\nHost: x\r\nX-Large: " + "a" * server.config.max_header_list_size)
        assert_includes s.gets("\r\n\r\n"), "400"
        assert_empty s.read
      end
    end
  end

  def test_errors_log_the_response_sent
    with_servers do |path, server, _|
      client = Tana::Client.unix(path)
      begin
        client.start
        { "/bad" => 400, "/charset" => 415, "/fail" => 500 }.each do |target, status|
          http1(path) do |s|
            s.write("GET #{target} HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n")
            head, body = s.read.split("\r\n\r\n", 2)
            assert_includes head, "HTTP/1.1 #{status}"
            assert_includes server.config.access_log.pop(timeout: 1), "status=#{status} bytes=#{body.bytesize} "
          end
          reply = client.request("GET", target)
          assert_equal status, reply.status
          assert_includes server.config.access_log.pop(timeout: 1), "status=#{status} bytes=#{reply.body.bytesize} "
        end
      ensure
        client.close
      end
    end
  end

  def check_upload_refusals(path, server, started)
    http1(path) do |socket|
      socket.write("POST /echo HTTP/1.1\r\nHost: x\r\nContent-Length: 4\r\nConnection: close\r\n\r\nabcd")
      assert_includes socket.read, "HTTP/1.1 503"
    end
    client = Tana::Client.unix(path, timeout: 2)
    client.start
    assert_equal 503, client.request("POST", "/echo", [], "abcd").status
    assert_empty started
    assert_equal 2, server.counters.event("limit.body_spool")
    assert_equal 0, server.stats["body_spooled_bytes"]
    assert_equal 0, server.stats["body_buffered_bytes"]
    assert_equal "abc", client.request("POST", "/echo", [], "abc").body
  ensure
    client&.close
  end

  def test_zero_spool_budget
    with_servers(disk: 0) do |path, server, started|
      check_upload_refusals(path, server, started)
      server.config.stream_request_bodies = true
      http1(path) do |socket|
        socket.write("POST /echo HTTP/1.1\r\nHost: x\r\nContent-Length: 4\r\nConnection: close\r\n\r\nabcd")
        assert_equal "abcd", socket.read.split("\r\n\r\n", 2).last
      end
    end
  end

  def test_spool_rewind_error
    spool = Tana::Server::BodySpool
    factory = spool.method(:new)
    spool.define_singleton_method(:new) do |budget, key|
      file = factory.call(budget, key)
      file.define_singleton_method(:rewind) { raise Errno::EIO }
      file
    end
    with_servers { |path, server, started| check_upload_refusals(path, server, started) }
  ensure
    spool.singleton_class.remove_method(:new)
  end

  def test_chunked_spool_preserves_binary_body_and_next_request
    with_servers(disk: 6) do |path, server, _|
      http1(path) do |socket|
        socket.write("POST /echo HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\n\r\n3\r\nabc\r\n")
        deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 1
        while server.stats["body_buffered_bytes"] != 3 && Process.clock_gettime(Process::CLOCK_MONOTONIC) < deadline
          sleep(0.005)
        end
        assert_equal 3, server.stats["body_buffered_bytes"]
        socket.write("2\r\n\xff\x00\r\n1\r\nz\r\n0\r\n\r\nGET / HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n".b)
        reply = socket.read
        assert_includes reply, "\r\n\r\nabc\xff\x00zHTTP/1.1 200".b
        assert reply.end_with?("GET")
        assert_equal 0, server.stats["body_spooled_bytes"]
      end
    end
  end

  def test_chunked_spool_threshold
    with_servers(disk: 0) do |path, server, _|
      server.config.body_rate_period = 2
      ["abc", "abcd"].each do |body|
        [true, false].each do |split|
          http1(path) do |socket|
            head = "POST /echo HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n"
            data = "#{body.size}\r\n#{body}\r\n"
            tail = "0\r\n\r\n"
            if split
              socket.write(head + data)
              socket.write(tail) unless socket.wait_readable(0.05)
            else
              socket.write(head + data + tail)
            end
            assert_includes socket.read, body.size == 3 ? "HTTP/1.1 200" : "HTTP/1.1 503"
          end
        end
      end
    end
  end

  def test_chunked_dispatch_at_buffer_limit
    with_servers do |path, server, started|
      server.config.stream_request_bodies = true
      server.config.body_rate_period = 2
      http1(path) do |s|
        s.write("POST /echo HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n2\r\nab\r\n")
        assert_nil started.pop(timeout: 0.05)
        s.write("1\r\nc\r\n")
        assert started.pop(timeout: 1)
        s.write("0\r\n\r\n")
        assert_equal "abc", s.read.split("\r\n\r\n", 2).last
      end
      ["abc", "abcd"].each do |chunk|
        http1(path) do |s|
          s.write("POST /echo HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n")
          s.write("#{chunk.size}\r\n#{chunk}\r\n")
          assert started.pop(timeout: 1)
          s.write("0\r\n\r\n")
          assert_equal chunk, s.read.split("\r\n\r\n", 2).last
        end
      end
    end
  end

  def test_http2_cancel_before_response_logs_no_status_or_bytes
    with_servers do |path, server, started|
      client = Tana::Client.unix(path, timeout: 1)
      begin
        client.start
        client.send_headers(1, [[":method", "GET"], [":scheme", "http"], [":authority", "x"], [":path", "/cancel"]], true)
        assert started.pop(timeout: 1)
        client.send_frame(Tana::HTTP2::Frame::RST_STREAM, 0, 1, [Tana::HTTP2::Frame::CANCEL].pack("N"))
        line = server.config.access_log.pop(timeout: 2)
        assert_includes line, "status=0 bytes=0 "
        assert_includes line, "reset=8"
      ensure
        client.close
      end
    end
  end

  def test_http1_rate_period_rolls_over_during_pause
    with_servers do |path, server, _|
      server.config.body_buffer_limit = 100
      http1(path) do |s|
        s.write("POST /echo HTTP/1.1\r\nHost: x\r\nContent-Length: 50\r\n\r\n0123456789")
        assert s.wait_readable(1)
        assert_includes s.gets, "408"
      end
    end
  end

  def test_http2_body_deadline
    with_servers do |path, server, _|
      client = Tana::Client.unix(path, timeout: 1)
      begin
        client.start
        client.send_headers(1, [[":method", "POST"], [":scheme", "http"], [":authority", "x"], [":path", "/echo"]], false)
        deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 1
        sleep(0.01) while server.counters.event("timeout.body") == 0 && Process.clock_gettime(Process::CLOCK_MONOTONIC) < deadline
        assert_equal 1, server.counters.event("timeout.body")
        reply = Tana::Client::Response.new
        client.send(:read_response, 1, reply)
        assert_equal 408, reply.status
      ensure
        client.close
      end
    end
  end
  def test_streaming_without_accepting_upgrade
    with_servers do |path, _, _|
      http1(path) do |socket|
        socket.write("GET /stream HTTP/1.1\r\nHost: x\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n\r\n")
        assert_equal "HTTP/1.1 200 OK\r\n", socket.gets
        assert_includes socket.read, "chunk"
      end
    end
  end

  def test_bad_trailers_after_dispatch
    with_servers do |path, server, started|
      server.config.stream_request_bodies = true
      http1(path) do |socket|
        socket.write("POST /echo HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n3\r\nabc\r\n")
        assert started.pop(timeout: 1)
        socket.write("0\r\nX_Bad: yes\r\n\r\n")
        assert_includes socket.gets, "400"
      end
    end
  end

  def test_idle_body_without_rate_limit
    with_servers do |path, server, _|
      server.config.min_body_rate = 0
      server.config.idle_timeout = 0.05
      http1(path) do |socket|
        socket.write("POST /echo HTTP/1.1\r\nHost: x\r\nContent-Length: 5\r\n\r\nab")
        assert socket.wait_readable(1)
        assert_includes socket.gets, "408"
      end
    end
  end

  def test_zero_body_limit_for_chunked_upload
    with_servers do |path, server, _|
      server.config.max_body_size = 0
      http1(path) do |socket|
        socket.write("POST /echo HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n1\r\na\r\n0\r\n\r\n")
        assert_includes socket.gets, "413"
      end
    end
  end
end
