require "test_helper"
require "socket"
require "timeout"
require "tana/client"
require "support/server_modes"

class TestStreamDrain < Minitest::Test
  include TanaTest
  include ServerModes

  MODES.each do |mode|
    [:h1, :h2].each do |protocol|
      define_method("test_#{mode}_#{protocol}_sse_drain") do
        check_drain(mode, protocol)
      end
    end
  end

  def check_drain(mode, protocol)
    ready = Queue.new
    finished = Queue.new
    app = lambda do |_request, response|
      response.sse do |stream|
        stream.comment("open")
        ready << stream
        wait_until { stream.draining? || stream.cancelled? }
        finished << [response.draining?, stream.cancelled?]
        stream.retry(1000) unless stream.cancelled?
      end
    end
    config = Tana::Server::Config.new
    config.protocol = protocol
    config.goaway_delay = 0.1
    config.drain_timeout = 3.0
    server = build_server(mode, config, app)
    port = server.listen_tcp("127.0.0.1", 0)
    server.start
    reader = Thread.new { read_stream(port, protocol) }
    stream = ready.pop(timeout: 5)
    refute_nil stream
    refute stream.draining?
    server.stop_accepting
    refute stream.draining?
    start = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    server.drain
    drained = true
    assert_operator Process.clock_gettime(Process::CLOCK_MONOTONIC) - start, :<, 2.0
    assert_equal [true, false], finished.pop(timeout: 1)
    assert_equal ": open\nretry: 1000\n\n", reader.value
  ensure
    server&.stop(0.1) unless drained
    reader&.join(1)
  end

  def read_stream(port, protocol)
    if protocol == :h2
      client = Tana::Client.tcp("127.0.0.1", port, timeout: 5.0)
      client.start
      return client.request("GET", "/events").body
    end

    TCPSocket.open("127.0.0.1", port) do |socket|
      socket.write("GET /events HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n")
      body = Timeout.timeout(5) { socket.read }.split("\r\n\r\n", 2).last
      chunks = Tana::HTTP1::Chunked.new
      chunks.feed(body)
      raise "incomplete chunked response" unless chunks.done?

      chunks.take_data
    end
  ensure
    client&.close
  end
end
