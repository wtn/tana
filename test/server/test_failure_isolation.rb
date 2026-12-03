require "support/connection_helper"
require "tana/server"
require "tana/server/deploy"
require "tana/server/reactor"

class TestFailureIsolation < Minitest::Test
  include ConnectionTest

  Server = Tana::Server
  AppFailure = Class.new(Exception)

  { threaded: Server, reactor: Server::Reactor }.each do |label, mode|
    define_method("test_#{label}_reports_app_exception_and_returns_500") do
      config = Server::Config.new
      errors = []
      config.error_handler = ->(error, _) { errors << error }
      failure = AppFailure.new("app failed")
      server = mode.new(->(_, _) { raise failure }, config)
      server.counters.request_started
      if mode == Server
        session = Server::Session.new(nil, server, nil, 1)
        transport = Server::Transport.new(session, 1, fields(GET), 0, 0.0)
      else
        session = Server::Reactor::HTTP2Session.new(server, nil, nil, "http", 1, "".b)
        transport = Server::Reactor::HTTP2Transport.new(session, 1, fields(GET), 0, 0.0)
      end
      def transport.send_head(status, fields, end_stream)
        self.response_status = status
      end
      if mode == Server
        transport.run
      else
        session.send(:run_stream, transport)
      end
      assert_equal [failure], errors
      assert_equal 500, transport.response_status
      assert_equal 0, server.counters.requests_active
    rescue AppFailure
      flunk "app exception escaped #{label} request handling"
    end
  end

  def test_pool_returns_slot_after_job_exception
    pool = Server::Pool.new(1, 0, 1.0, 30.0)
    started = Queue.new
    job = Object.new
    job.define_singleton_method(:run) do
      Thread.current.report_on_exception = false
      started << Thread.current
      raise AppFailure
    end
    pool.submit(job)
    worker = started.pop(timeout: 2)
    assert worker
    wait_until(timeout: 2) { !worker.alive? || pool.busy.zero? }
    assert_equal 0, pool.busy, "failed job kept the only pool slot"

    result = Queue.new
    next_job = Object.new
    next_job.define_singleton_method(:run) { result << :ran }
    next_job.define_singleton_method(:refuse) { result << :refused }
    pool.submit(next_job)
    assert_equal :ran, result.pop(timeout: 2)
  ensure
    pool&.stop
  end

  [:select, :io_event].each do |selector|
    define_method("test_#{selector}_runs_next_fiber_after_app_exception") do
      config = Server::Config.new
      config.selector = selector
      reactor = Server::Reactor.new(nil, config)
      events = []
      begin
        scheduler = reactor.send(:build_scheduler, 0.1) { |error| events << error }
      rescue LoadError
        raise unless selector == :io_event

        skip "io-event gem not installed"
      end
      Fiber.set_scheduler(scheduler)
      failure = AppFailure.new("app failed")
      Fiber.schedule { raise failure }
      Fiber.schedule { events << :next }
      begin
        scheduler.run
      rescue AppFailure => error
        flunk "app exception escaped the #{selector} scheduler: #{error.message}"
      end
      assert_includes events, failure
      assert_includes events, :next
      assert_equal 0, scheduler.active
    ensure
      scheduler&.shutdown
      Fiber.set_scheduler(nil) if scheduler
    end
  end

  def test_reactor_contains_script_error_from_error_handler
    config = Server::Config.new
    calls = []
    config.error_handler = lambda do |error, context|
      calls << [error.message, context]
      raise ScriptError, "logger failed"
    end
    reactor = Server::Reactor.new(nil, config)
    reactor.error(RuntimeError.new("app failed"), "request")
    assert_equal [["app failed", "request"]], calls
  rescue ScriptError => error
    flunk "error handler exception escaped the reactor: #{error.message}"
  end

  def test_redirect_accept_loop_survives_failed_peer_lookup
    client, peer = UNIXSocket.pair
    def client.remote_address
      raise Errno::ECONNRESET
    end

    listener = Object.new
    attempts = 0
    listener.define_singleton_method(:accept) do
      attempts += 1
      raise IOError, "listener closed" if attempts > 1

      client
    end
    listener.define_singleton_method(:closed?) { attempts > 1 }
    redirect = Server::Deploy::HTTPRedirect.new(nil, 0, socket: listener)
    redirect.send(:accept_loop)
    assert_predicate client, :closed?
    assert_equal 2, attempts
  rescue Errno::ECONNRESET
    flunk "peer lookup ended the redirect accept loop"
  ensure
    client&.close
    peer&.close
  end

  def test_raising_error_handler_does_not_kill_reactor
    config = Server::Config.new
    config.goaway_delay = 0.0
    config.error_handler = ->(_, _) { raise "handler boom" }
    app = ->(req, res) { req.path == "/boom" ? raise("app boom") : res.deliver("ok") }
    reactor = Server::Reactor.new(app, config)
    port = reactor.listen_tcp("127.0.0.1", 0)
    reactor.start

    sock = TCPSocket.new("127.0.0.1", port)
    sock.write("GET /boom HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n")
    sock.read if sock.wait_readable(0.5)
    sleep(0.05)
    assert reactor.alive?, "raising error_handler terminated the reactor"
  ensure
    sock&.close
    reactor&.stop(1.0)
  end

  def test_raising_error_handler_does_not_leak_threaded_connection
    config = Server::Config.new
    config.goaway_delay = 0.0
    config.error_handler = ->(_, _) { raise "handler boom" }
    threaded = Server.new(->(_, res) { res.deliver("ok") }, config)
    port = threaded.listen_tcp("127.0.0.1", 0)
    threaded.start

    sock = TCPSocket.new("127.0.0.1", port)
    sock.write("GET / HTTP/1.1\r\nHost: x\r\n\r\n")
    sleep(0.1)
    sock.close
    wait_until(timeout: 1.5) { threaded.connection_count == 0 }
  ensure
    sock&.close unless sock&.closed?
    threaded&.stop(1.0)
  end
end
