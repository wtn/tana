require "support/server_helper"

class TestServerWriter < Minitest::Test
  include ServerTest

  def test_nonblocking_requests_do_not_start_writer_thread
    start_server
    c = client
    10.times do
      response = c.request("GET", "/")
      assert_equal 200, response.status
      assert_equal "hello", response.body
    end
    assert_equal 0, @server.counters.event("writer.started")
  end

  def writable_client(window = Tana::HTTP2::Frame::DEFAULT_WINDOW_SIZE)
    socket = UNIXSocket.new(@path)
    # NetBSD refuses 262,144 with the default kern.sbmax.
    size = 262_144
    begin
      socket.setsockopt(Socket::SOL_SOCKET, Socket::SO_RCVBUF, size)
    rescue Errno::ENOBUFS
      size /= 2
      retry if size >= 65_536
    end
    one = Tana::Client.new(socket, timeout: 5.0)
    @clients << one
    one.start(window)
    one
  end

  def test_large_response_with_writable_socket_does_not_start_writer
    app = lambda do |_request, response|
      response["content-type"] = "application/octet-stream"
      response.deliver("z" * 200_000)
    end
    start_server(app) { |config| config.send_buffer_size = 262_144 }

    # Default 64 KiB client receive window waits for WINDOW_UPDATE, while
    # inline write_now writes each window directly without starting the writer.
    response = writable_client.request("GET", "/big")

    assert_equal 200, response.status
    assert_equal 200_000, response.body.bytesize
    assert_equal "z" * 200_000, response.body
    assert_equal 0, @server.counters.event("writer.started")
  end

  def test_stalled_socket_starts_writer_lazily_and_completes
    app = lambda do |_request, response|
      response["content-type"] = "application/octet-stream"
      response.deliver("z" * 512_000)
    end
    start_server(app) do |config|
      config.send_buffer_size = 8_192
    end

    c = Tana::Client.unix(@path, timeout: 5.0)
    c.start(16 * 1024 * 1024)
    @clients << c
    c.send_headers(1, [[":method", "GET"], [":scheme", "http"], [":authority", "localhost"], [":path", "/big"]], true)
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 2.0
    sleep(0.01) until @server.counters.event("writer.started") == 1 || Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
    assert_equal 1, @server.counters.event("writer.started")

    response = Tana::Client::Response.new
    c.send(:read_response, 1, response)
    assert_equal 200, response.status
    assert_equal 512_000, response.body.bytesize
    assert_equal "z" * 512_000, response.body
  end

  def test_goaway_flushes_when_writer_was_never_started
    start_server
    socket = UNIXSocket.new(@path)
    begin
      socket.write(Frame::PREFACE)
      out = String.new(encoding: Encoding::BINARY)
      Frame.write_settings(out, 0)
      # Invalid frame: SETTINGS (type 4) with stream id 1 triggers a protocol
      # error GOAWAY on a connection that never needed a writer thread.
      out << "\x00\x00\x00\x04\x00\x00\x00\x00\x01".b
      socket.write(out)

      received = String.new(encoding: Encoding::BINARY)
      5.times do
        break unless socket.wait_readable(0.5)

        chunk = socket.read_nonblock(4096, exception: false)
        break if chunk.nil?
        next if chunk == :wait_readable

        received << chunk
        break if received.include?("stream")
      end

      assert_includes received, "stream"
      assert_equal 0, @server.counters.event("writer.started")
    ensure
      socket.close
    end
  end

  # A body that the socket buffers hold whole: NetBSD takes half of
  # the buffer size with the default kern.sbmax.
  def buffered_size
    one, other = UNIXSocket.pair
    Tana::Server::Listener.send_buffer(one, 262_144) == 262_144 ? 200_000 : 100_000
  ensure
    one&.close
    other&.close
  end

  def test_per_stream_output_budget_flushes_inline_without_starting_writer
    size = buffered_size
    app = lambda do |_request, response|
      response["content-type"] = "application/octet-stream"
      response.deliver("q" * size)
    end
    start_server(app) do |config|
      config.send_buffer_size = 262_144
      config.stream_output_budget = 32_768
      config.output_high_water = 1_048_576
    end

    # Huge HTTP/2 receive window (16 MiB): stream_output_budget bounds
    # buffered output and flushes inline through write_now when the socket
    # is writable.
    response = writable_client(16 * 1024 * 1024).request("GET", "/budget")

    assert_equal 200, response.status
    assert_equal "q" * size, response.body
    assert_equal 0, @server.counters.event("writer.started")
  end

  def test_drain_output_write_timeout_ends_stalled_connection
    app = lambda do |_request, response|
      response["content-type"] = "application/octet-stream"
      response.deliver("s" * 2_000_000)
    end
    start_server(app) do |config|
      config.send_buffer_size = 8_192
      config.write_timeout = 0.15
    end

    c = Tana::Client.unix(@path, timeout: 5.0)
    c.start(16 * 1024 * 1024)
    @clients << c
    c.send_headers(1, [[":method", "GET"], [":scheme", "http"], [":authority", "localhost"], [":path", "/stall"]], true)

    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 2.0
    sleep(0.01) until @server.connection_count == 0 || Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
    assert_equal 0, @server.connection_count
    assert_operator @server.counters.event("timeout.write"), :>=, 1
  end
end
