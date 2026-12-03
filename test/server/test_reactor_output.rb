require "support/connection_helper"
require "tana/server/reactor"

class TestReactorOutput < Minitest::Test
  include ConnectionTest

  class Writer
    attr_accessor :on_write
    attr_reader :writes

    def initialize
      @writes = []
    end

    def write_nonblock(bytes, exception: false)
      @writes << bytes.bytesize
      @on_write&.call
      bytes.bytesize
    end
  end

  def setup
    @writer = Writer.new
    @reactor = Tana::Server::Reactor.new(nil)
    @session = Tana::Server::Reactor::HTTP2Session.new(@reactor, @writer, nil, "http", 1, "")
    @peer = started
    @peer.headers(1, GET)
    @session.instance_variable_set(:@engine, @peer.connection)
    @stream = transport(1)
  end

  def transport(id)
    stream = @peer.connection.stream(id)
    t = Tana::Server::Reactor::HTTP2Transport.new(@session, id, stream.fields, 0, 0.0)
    @session.instance_variable_get(:@transports)[id] = t
    t
  end

  def test_window_returns_during_flush
    @writer.on_write = lambda do
      @writer.on_write = nil
      @peer.window_update(0, 10_000)
      @peer.window_update(1, 10_000)
    end
    @stream.define_singleton_method(:wait_window) { |_| raise "missed window update" }
    @stream.send_response(200, fields([]), "x" * 70_000)
    assert_equal 2, @writer.writes.size
  end

  def test_tunnel_write_has_a_deadline
    @stream.tunnel = true
    @reactor.config.write_timeout = 0
    error = assert_raises(Tana::Error) { @stream.send_response(200, fields([]), "x" * 70_000) }
    assert_equal "TIMEOUT-WRITE", error.rule
  end

  def test_stream_reset_during_flush
    @writer.on_write = -> { @stream.reset_code = Tana::HTTP2::Frame::CANCEL }
    @stream.define_singleton_method(:wait_window) { |_| raise "missed reset" }
    error = assert_raises(Tana::Error) { @stream.send_response(200, fields([]), "x" * 70_000) }
    assert_equal "STREAM-CANCELLED", error.rule
  end

  def test_output_budget_splits_data_with_send_window_available
    @reactor.config.stream_output_budget = 4096
    @reactor.config.output_high_water = 8192
    @stream.send_response(200, fields([]), "x" * 40_000)
    assert_operator @writer.writes.size, :>=, 10
    assert_operator @writer.writes.max, :<=, 4096 + 9
  end

  def test_shared_output_limit_while_writer_is_busy
    @reactor.config.output_high_water = 4096
    @reactor.config.stream_output_budget = 0
    @peer.headers(3, GET)
    other = transport(3)
    bytes = "x" * 8192
    accepted = []
    @writer.on_write = lambda do
      @writer.on_write = nil
      accepted << other.send_some(bytes, 0)
      accepted << other.send_some(bytes, 0)
    end
    @stream.send_response(200, fields([]), "x")
    assert_operator accepted.first, :>, 0
    assert_operator accepted.first, :<=, 4096
    assert_equal 0, accepted.last
    assert_operator other.send_some(bytes, accepted.first), :>, 0
  end
end
