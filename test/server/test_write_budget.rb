require "test_helper"
require "objspace"
require "tana/server/http1"
require "tana/server/tls/socket"
require "tana/server/upgrade"
require "tana/server/reactor"

class TestWriteBudget < Minitest::Test
  include TanaTest

  class Socket
    attr_reader :time, :waits, :output, :closed

    def initialize
      @time = 0.0
      @waits = []
      @output = +""
      @steps = []
    end

    def script(*steps)
      @steps = steps
    end

    def write_nonblock(bytes, exception:)
      step = @steps.shift || bytes.bytesize
      return step if Symbol === step

      @output << bytes.byteslice(0, step)
      step
    end

    def wait_readable(limit)
      wait(:read, limit)
    end

    def wait_writable(limit)
      wait(:write, limit)
    end

    def wait(direction, limit)
      @waits << [direction, limit]
      @time += [0.75, limit].min
      limit >= 0.75 ? self : nil
    end

    def close
      @closed = true
    end
  end

  def setup
    @server = Tana::Server.new(nil)
    @server.config.write_timeout = 1.0
    @io = Socket.new
    @io.script(:wait_writable, 1, :wait_readable)
    @connection = Tana::Server::HTTP1::Connection.new(@server, nil, @io, "", "http", "")
    @http = Tana::Server::HTTP1::Transport.new(@connection, @io, @server, +"", +"")
    @tls = Tana::Server::TLS::Socket.new(@io, @io, 1.0)
    @upgrade = Tana::Server::Upgrade::Transport.new(@io, @server, "", "")
    io = @io
    [@connection, @http, @tls, @upgrade].each do |writer|
      writer.define_singleton_method(:write_clock) { io.time }
    end
  end

  def teardown
    @upgrade.close
  end

  def assert_trickle_timeout
    assert_equal [[:write, 1.0], [:read, 0.25 + 1.0 / 1024]], @io.waits
    assert_equal "a", @io.output
  end

  def test_http_response
    assert_rule("TIMEOUT-WRITE") { @http.send_data("ab", false) }
    assert_trickle_timeout
    assert @io.closed
    assert_equal 1, @server.counters.event("timeout.write")
  end

  def test_raw_reply
    error = assert_raises(IOError) { @connection.send(:write_raw, "ab") }
    assert_equal "write timed out", error.message
    assert_trickle_timeout
  end

  def test_tls
    error = assert_raises(IOError) { @tls.write("ab") }
    assert_equal "TLS write timed out", error.message
    assert_trickle_timeout
  end

  def test_upgrade
    assert_rule("TIMEOUT-WRITE") { @upgrade.send_data("ab", false) }
    assert_trickle_timeout
    assert @io.closed
    assert_equal 1, @server.counters.event("timeout.write")
  end

  def test_wait_time_carries_across_response_chunks
    @http.send_data("a", false)
    assert_rule("TIMEOUT-WRITE") { @http.send_data("b", false) }
    assert_trickle_timeout
  end

  def test_cancellation_during_a_wait_takes_precedence
    upgrade = @upgrade
    @io.define_singleton_method(:wait_readable) do |limit|
      upgrade.close
      wait(:read, limit)
    end
    assert_rule("STREAM-CANCELLED") { @upgrade.send_data("ab", false) }
    assert_equal 0, @server.counters.event("timeout.write")
  end

  def test_next_http_request_gets_a_fresh_budget
    @http.send_data("a", false)
    request = "GET / HTTP/1.1\r\nHost: example.test\r\n\r\n"
    parser = Tana::HTTP1::Request.new
    parser.parse(request, request.bytesize, "http", Tana::HTTP1::Request::MAX_LENGTH)
    @http.prepare(Tana::Fields.new(parser.block), parser, 3)
    @http.send_data("b", false)
    assert_equal [[:write, 1.0], [:read, 1.0]], @io.waits
    assert_equal "ab", @io.output
  end

  def test_progress_can_sustain_a_write_longer_than_the_timeout
    @io.script(:wait_readable, 768, :wait_writable, 768)
    bytes = "a" * 1536
    assert_equal bytes.bytesize, @tls.write(bytes)
    assert_equal bytes, @io.output
    assert_equal 1.5, @io.time
  end

  def test_fast_write_restores_at_most_the_original_timeout
    @io.script(:wait_writable, 1, 2048, :wait_readable, 1, :wait_writable)
    assert_equal 1, @tls.write("a")
    assert_equal 2048, @tls.write("x" * 2048)
    assert_raises(IOError) { @tls.write("bc") }
    assert_equal [[:write, 1.0], [:read, 1.0], [:write, 0.25 + 1.0 / 1024]], @io.waits
  end

  def test_tls_write_retries_the_same_bytes_after_a_read_wait
    @io.script(2, :wait_readable, 2)
    assert_equal 4, @tls.write("abcd")
    assert_equal "abcd", @io.output
    assert_equal [[:read, 1.0]], @io.waits
  end

  def test_tls_reads_into_the_supplied_buffer_after_a_write_wait
    buffers = []
    @io.define_singleton_method(:read_nonblock) do |_size, buffer, exception:|
      buffers << buffer
      buffers.length == 1 ? :wait_writable : buffer.replace("abc")
    end
    buffer = "stale".b
    assert_same buffer, @tls.read_nonblock(16, buffer, exception: false)
    assert_equal "abc", buffer
    assert_equal 2, buffers.size
    buffers.each { |used| assert_same buffer, used }
    assert_equal [:write], @io.waits.map(&:first)
  end

  def test_http1_defer_in_the_middle_of_a_utf8_character
    body = "é" * 32_769
    @io.output.force_encoding(Encoding::BINARY)
    @io.script(65_535, :wait_writable)
    @http.send(:write_last, body)
    assert_equal 3, @server.response_budget.used
    @http.flush_deferred_body
    assert_equal body.b, @io.output
    assert_equal 0, @server.response_budget.used
  rescue IndexError => error
    @http.release_deferred
    flunk "#{error.message}, #{@server.response_budget.used} bytes still reserved"
  end

  def test_http2_defer_in_the_middle_of_a_utf8_character
    body = "é" * 32_769
    session = Tana::Server::Session.new(@io, @server, "127.0.0.1", 1)
    fields = Tana::Fields.new(Tana::HTTP2::HPACK::Block.new)
    transport = Tana::Server::Transport.new(session, 1, fields, 0, 0.0)
    def session.pump(transport) = nil
    def session.kick_writer = nil

    assert session.send(:defer, transport, body, 65_535, 0, fields)
    assert_equal 3 + Tana::Server::DeferredResponses::DEFER_OVERHEAD, @server.response_budget.used
    assert_equal body.b.byteslice(65_535, 3), transport.deferred_body
    session.send(:undeferred, transport)
    assert_equal 0, @server.response_budget.used
  rescue IndexError => error
    session.send(:undeferred, transport)
    flunk "#{error.message}, #{@server.response_budget.used} bytes still reserved"
  end

  def test_threaded_http2_write_all_charges_retained_storage_during_wait
    session = Tana::Server::Session.new(@io, @server, "127.0.0.1", 1)
    body = "a".b * 262_144
    @io.script(body.bytesize - 1000, :wait_writable)
    budget = @server.response_budget
    retried = nil
    charged = nil
    @io.define_singleton_method(:write_nonblock) do |bytes, exception:|
      retried = bytes if charged
      super(bytes, exception: exception)
    end
    @io.define_singleton_method(:wait_writable) do |limit|
      charged = budget.used
      super(limit)
    end

    session.send(:write_all, body, 5.0)
    assert_equal body, @io.output
    assert_equal 0, budget.used
    assert_equal 1000, retried.bytesize
    backing = ObjectSpace.reachable_objects_from(retried).grep(String).map(&:bytesize).max || 0
    assert_operator charged, :>=, [retried.bytesize, backing].max, "blocked write retains more than the reservation"
  end

  def test_empty_reservation_leaves_the_address_of_another_reservation
    budget = @server.response_budget
    assert budget.reserve("a", 0)
    assert budget.reserve("a", 100)
    budget.release("a", 100)
    budget.release("a", 0)
    assert_equal 0, budget.used
  end

  def test_access_log_error_goes_to_the_error_handler
    errors = []
    log = Object.new
    log.define_singleton_method(:log) { |_line| raise "log disk full" }
    @server.config.access_log = log
    @server.config.error_handler = ->(error, context) { errors << [error.message, context] }
    request = Tana::Request.new(Tana::Fields.new(Tana::HTTP2::HPACK::Block.new), nil)
    transport = Tana::Server::Transport.new(nil, 1, request.fields, 0, 0.0)

    @server.stream_finished(1, transport, request)
    assert_equal [["log disk full", "access log"]], errors
  end

  def test_access_log_token_escapes_a_backslash
    assert_equal "/log?b=\\x5cx0aFAKE", @server.send(:escape_log_token, "/log?b=\\x0aFAKE")
  end

  def test_http2_pending_output_survives_partial_writes_and_both_waits
    reactor = Tana::Server::Reactor.new(nil)
    session = Tana::Server::Reactor::HTTP2Session.new(reactor, @io, "", "https", 1, "")
    @io.script(2, :wait_readable, 1, :wait_writable, 2)
    session.instance_variable_set(:@pending, "abcde")
    session.send(:write_pending, 5.0)
    session.send(:write_pending, 5.0)
    assert_equal "abcde", @io.output
    assert_equal [:read, :write], @io.waits.map(&:first)
    refute session.dead?
  end

  def test_websocket_writes_wait_for_tls_input
    reactor = Tana::Server::Reactor.new(nil)
    [:threaded, :reactor, :upgrade].each do |mode|
      io, peer = UNIXSocket.pair
      def io.write_nonblock(bytes, exception:)
        return :wait_readable unless wait_readable(0)

        read(1)
        bytes.bytesize
      end
      transport = case mode
      when :threaded
        Tana::Server::HTTP1::Transport.new(@connection, io, @server, +"", +"")
      when :reactor
        Tana::Server::Reactor::HTTP1Transport.new(@connection, io, reactor, +"", +"")
      when :upgrade
        Tana::Server::Upgrade::Transport.new(io, @server, "", "")
      end
      assert_equal 0, transport.send_some("frame", 0)
      assert_equal 0, transport.wait(0.001), mode
      peer.write("k")
      assert_equal 2, transport.wait(0.1), mode
      assert_equal 5, transport.send_some("frame", 0), mode
    ensure
      transport&.close
      peer&.close
      io&.close
    end
  end

  def test_websocket_wait_clears_write_needs_read
    reactor = Tana::Server::Reactor.new(nil)
    [:threaded, :reactor, :upgrade].each do |mode|
      io, peer = UNIXSocket.pair
      transport = case mode
      when :threaded
        Tana::Server::HTTP1::Transport.new(@connection, io, @server, +"", +"")
      when :reactor
        Tana::Server::Reactor::HTTP1Transport.new(@connection, io, reactor, +"", +"")
      when :upgrade
        Tana::Server::Upgrade::Transport.new(io, @server, "", "")
      end
      transport.instance_variable_set(:@write_needs_read, true)
      peer.write("k")
      assert_equal 2, transport.wait(0.1), mode
      refute transport.instance_variable_get(:@write_needs_read), "#{mode} left @write_needs_read stuck true after wait returned 2"
    ensure
      transport&.close
      peer&.close
      io&.close
    end
  end
end
