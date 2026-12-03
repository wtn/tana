require "support/connection_helper"
require "tana/server/reactor"
require "tana/testing/transport"

class TestWebSocketConcurrency < Minitest::Test
  include ConnectionTest

  WS = Tana::WebSocket
  Reactor = Tana::Server::Reactor

  # The window stays closed until the test lets the writer finish.
  class PausedTransport < Tana::Testing::Transport
    attr_reader :writing, :resume

    def initialize(chunks)
      super
      self.window = 0
      @writing = Queue.new
      @resume = Queue.new
      send_head(200, Tana::Fields.new(Tana::HTTP2::HPACK::Block.new), false)
    end

    def send_data(bytes, end_stream)
      @writing << true
      @resume.pop
      super
    end

    def send_some(bytes, offset)
      @writing << true
      super
    end
  end

  def with_paused_writer(chunks, operation)
    transport = PausedTransport.new(chunks)
    socket = WS::Connection.new(transport)
    writer = Thread.new { operation.call(socket) }
    assert transport.writing.pop(timeout: 2), "writer did not reach the transport"
    caller = Thread.new { yield socket }
    assert caller.join(0.5), "caller was waiting for the blocked writer"
    caller.value
  ensure
    transport.resume.close
    writer&.join(2)
    caller&.join(2)
  end

  def test_enqueue_returns_while_the_first_pong_waits_for_credit
    input = WS.append_masked("".b, WS::PING, "ping", true, "abcd")
    WS.append_masked(input, WS::TEXT, "next", true, "abcd")
    accepted = with_paused_writer([input], ->(socket) { socket.read }) do |socket|
      socket.enqueue("broadcast")
    end
    assert accepted
  end

  def test_shutdown_returns_while_an_application_write_is_blocked
    with_paused_writer([], ->(socket) { socket.write("message") }) do |socket|
      socket.shutdown(WS::GOING_AWAY)
    end
  end

  def test_repeated_wakes_interrupt_the_same_http1_wait_only_once
    interrupts = []
    scheduler = Object.new
    scheduler.define_singleton_method(:fiber_interrupt) { |fiber, error| interrupts << [fiber, error] }
    reactor = Reactor.new(nil)
    reactor.define_singleton_method(:scheduler) { scheduler }
    io = Object.new
    def io.read_nonblock(*) = :wait_readable
    def io.wait_readable(*) = Fiber.yield(:waiting)
    transport = Reactor::HTTP1Transport.new(nil, io, reactor, "".b, "".b)
    reader = Fiber.new do
      transport.wait(1.0)
      Fiber.yield(:in_app)
      :done
    end
    assert_equal :waiting, reader.resume
    2.times { transport.wake }
    assert_equal 1, interrupts.size, "duplicate interrupt would reach the next app wait"
    assert_equal :in_app, reader.raise(interrupts.first.last)
    assert_equal :done, reader.resume
  end

  def test_io_event_wakes_do_not_interrupt_the_next_app_wait
    begin
      require "tana/server/scheduler/io_event"
    rescue LoadError
      skip "io-event gem not installed"
    end
    errors = []
    scheduler = Tana::Server::IOEventScheduler.new { |error| errors << error }
    Fiber.set_scheduler(scheduler)
    reactor = Reactor.new(nil)
    reactor.define_singleton_method(:scheduler) { scheduler }
    io, peer = UNIXSocket.pair
    transport = Reactor::HTTP1Transport.new(nil, io, reactor, "".b, "".b)
    events = []
    Fiber.schedule do
      scheduler.after(0.001) { 2.times { transport.wake } }
      events << transport.wait(1.0)
      sleep(0.005)
      events << :done
    end
    scheduler.run
    assert_empty errors, "a WebSocket wake escaped into the application"
    assert_equal [2, :done], events
  ensure
    scheduler&.shutdown
    Fiber.set_scheduler(nil) if scheduler
    io&.close
    peer&.close
  end

  def test_queued_frames_stay_behind_an_active_write
    transport = PausedTransport.new([])
    socket = WS::Connection.new(transport)
    writer = Thread.new { socket.write("first") }
    assert transport.writing.pop(timeout: 2)
    transport.window = 1024
    other = Thread.new { socket.enqueue("second") }
    assert other.join(0.5), "enqueue waited for the active write"
    assert other.value
    assert_empty transport.body
    transport.resume.close
    writer.value
    socket.flush
    expected = "".b
    WS.append(expected, WS::TEXT, "first", true)
    WS.append(expected, WS::TEXT, "second", true)
    assert_equal expected, transport.body
  ensure
    transport.resume.close
    writer&.join(2)
    other&.join(2)
  end

  def test_http2_websocket_write_from_another_thread_uses_the_reactor
    reactor = Reactor.new(nil)
    reactor.listen_tcp("127.0.0.1", 0)
    reactor.start
    writes = Queue.new
    io = Object.new
    io.define_singleton_method(:write_nonblock) do |bytes, exception:|
      writes << reactor.on_reactor?
      bytes.bytesize
    end
    peer = started
    headers = [
      [":method", "CONNECT"], [":scheme", "http"], [":authority", "example.com"],
      [":path", "/cable"], [":protocol", "websocket"], ["sec-websocket-version", "13"],
    ]
    peer.headers(1, headers, end_stream: false)
    assert_predicate peer.connection.stream(1), :tunnel
    peer.connection.send_head(1, 200, fields([]), false)
    peer.drain
    session = Reactor::HTTP2Session.new(reactor, io, nil, "http", 1, "".b)
    session.instance_variable_set(:@engine, peer.connection)
    transport = Reactor::HTTP2Transport.new(session, 1, peer.connection.stream(1).fields, -1, 0.0)
    transport.tunnel = true
    socket = WS::Connection.new(transport)
    refute reactor.on_reactor?
    socket.write("message")
    assert_equal true, writes.pop(timeout: 2), "WebSocket output ran on the caller thread"
  ensure
    reactor&.stop(1.0)
  end
end
