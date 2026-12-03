require "test_helper"
require "tmpdir"
require "timeout"
require "socket"
require "tana"
require "tana/client"
require "tana/server/reactor"

class TestIOEventScheduler < Minitest::Test
  include TanaTest

  def io_event_available?
    require "io/event"
    true
  rescue LoadError
    false
  end

  def test_config_selector_option_and_validation
    Tana.reset_config!
    assert_equal :auto, Tana.config.selector

    Tana.configure { |c| c.selector = :select }
    assert_equal :select, Tana.config.selector

    Tana.configure { |c| c.selector = "io_event" }
    assert_equal :io_event, Tana.config.selector

    Tana.configure { |c| c.selector = :auto }
    assert_equal :auto, Tana.config.selector

    assert_raises(ArgumentError) { Tana.config.selector = :bogus }
  ensure
    Tana.reset_config!
  end

  def test_reactor_chooses_scheduler_from_config_selector
    app = ->(_req, res) { res.deliver("ok") }

    # :select always picks pure-Ruby Scheduler even when io-event is installed.
    Dir.mktmpdir("tana-sel-select") do |dir|
      config = Tana::Server::Config.new
      config.selector = :select
      config.goaway_delay = 0.0
      server = Tana::Server::Reactor.new(app, config)
      server.listen_unix(File.join(dir, "s.sock"))
      server.start
      begin
        assert_instance_of Tana::Server::Scheduler, server.scheduler
      ensure
        server.stop(1.0)
      end
    end

    skip "io-event gem not installed" unless io_event_available?

    # :io_event and :auto pick IOEventScheduler when io-event is installed.
    [:io_event, :auto].each do |choice|
      Dir.mktmpdir("tana-sel-#{choice}") do |dir|
        config = Tana::Server::Config.new
        config.selector = choice
        config.goaway_delay = 0.0
        server = Tana::Server::Reactor.new(app, config)
        server.listen_unix(File.join(dir, "s.sock"))
        server.start
        begin
          assert_instance_of Tana::Server::IOEventScheduler, server.scheduler
        ensure
          server.stop(1.0)
        end
      end
    end
  end

  def test_operation_interrupts_from_local_and_remote_threads
    skip "io-event gem not installed" unless io_event_available?
    require "tana/server/scheduler/io_event"

    scheduler = Tana::Server::IOEventScheduler.new
    Fiber.set_scheduler(scheduler)
    delivered = []
    [false, true].each do |remote|
      target = Object.new
      target.define_singleton_method(:alive?) { true }
      target.define_singleton_method(:raise) { |error| delivered << error.message }
      interrupt = proc { scheduler.fiber_interrupt(target, IOError.new(remote.to_s)) }
      remote ? Thread.new(&interrupt).join : interrupt.call
      scheduler.fiber {}
      scheduler.run
    end
    assert_equal ["false", "true"], delivered
  ensure
    scheduler&.shutdown
    Fiber.set_scheduler(nil) if scheduler
  end

  def test_last_fiber_can_leave_a_timer_and_cross_thread_work
    skip "io-event gem not installed" unless io_event_available?
    require "tana/server/scheduler/io_event"

    scheduler = Tana::Server::IOEventScheduler.new
    events = []
    Fiber.set_scheduler(scheduler)
    Fiber.schedule do
      Fiber.blocking do
        Thread.new { scheduler.post { events << :post } }.value
      end
      scheduler.after(0) { events << :timer }
    end
    scheduler.run
    assert_equal [:timer, :post], events
    assert_equal 0, scheduler.active
  ensure
    scheduler&.shutdown
    Fiber.set_scheduler(nil) if scheduler
  end

  def test_io_deadlines_mix_with_shorter_waits_and_cancel_out_of_order
    skip "io-event gem not installed" unless io_event_available?
    require "tana/server/scheduler/io_event"

    pairs = Array.new(5) { IO.pipe }
    events = []
    order = [4, 2, 3, 0, 1]
    scheduler = Tana::Server::IOEventScheduler.new
    Fiber.set_scheduler(scheduler)
    pairs.each_with_index do |(reader, _), index|
      Fiber.schedule do
        ready = reader.wait_readable(index == 4 ? 0.01 : 1.0)
        events << [index, !!ready]
        pairs[order[events.size]].last.write("x") if events.size < order.size
      end
    end
    scheduler.run
    assert_equal [[4, false], [2, true], [3, true], [0, true], [1, true]], events
    assert_nil scheduler.instance_variable_get(:@first_wait)
    assert_nil scheduler.instance_variable_get(:@last_wait)
    assert_empty scheduler.instance_variable_get(:@timers)
  ensure
    scheduler&.shutdown
    Fiber.set_scheduler(nil) if scheduler
    pairs&.flatten&.each(&:close)
  end

  def test_io_deadlines_expire_and_release_fibers
    skip "io-event gem not installed" unless io_event_available?
    require "tana/server/scheduler/io_event"

    reader, writer = IO.pipe
    scheduler = Tana::Server::IOEventScheduler.new
    Fiber.set_scheduler(scheduler)
    results = []
    Fiber.schedule do
      3.times { results << !!reader.wait_readable(0.005) }
    end
    scheduler.run
    assert_equal [false, false, false], results
    pool = scheduler.instance_variable_get(:@wait_pool)
    assert_equal 1, pool.size
    assert_nil pool.first.fiber
    assert_nil pool.first.previous
    assert_nil pool.first.following
  ensure
    scheduler&.shutdown
    Fiber.set_scheduler(nil) if scheduler
    reader&.close
    writer&.close
  end

  def test_slow_keep_alive_request_yields_before_rearming
    skip "io-event gem not installed" unless io_event_available?
    require "tana/server/scheduler/io_event"

    turns = Queue.new
    config = Tana::Server::Config.new
    config.selector = :io_event
    app = lambda do |_request, response|
      sleep 0.005
      response.deliver("ok")
    end
    server = Tana::Server::Reactor.new(app, config)
    server.define_singleton_method(:yield_turn) do
      turns << true
      super()
    end
    port = server.listen_tcp("127.0.0.1", 0)
    server.start
    socket = TCPSocket.new("127.0.0.1", port)
    socket.write("GET / HTTP/1.1\r\nHost: test\r\n\r\n")
    assert turns.pop(timeout: 1)
    socket.write("GET / HTTP/1.1\r\nHost: test\r\nConnection: close\r\n\r\n")
    socket.timeout = 2
    assert_equal 2, socket.read.scan("HTTP/1.1 200").size
  ensure
    socket&.close
    server&.stop(1.0)
  end

  def test_io_event_scheduler_primitives_timers_io_and_threads
    skip "io-event gem not installed" unless io_event_available?
    require "tana/server/scheduler/io_event"

    results = {}
    errors = []
    thread = Thread.new do
      scheduler = Tana::Server::IOEventScheduler.new { |err| errors << err }
      Fiber.set_scheduler(scheduler)
      begin
        # 1. Timeout.timeout with default and explicit exception classes.
        Fiber.schedule do
          results[:timeout_default] =
            begin
              Timeout.timeout(0.05) { sleep(1.0) }
              :no_timeout
            rescue Timeout::Error
              :ok
            end
        end

        Fiber.schedule do
          results[:timeout_custom] =
            begin
              Timeout.timeout(0.05, Timeout::Error) { sleep(1.0) }
              :no_timeout
            rescue Timeout::Error
              :ok
            end
        end

        # 2. Bare sleep stays asleep until interrupted.
        sleeper = Fiber.schedule do
          begin
            sleep
            results[:bare_sleep] = :returned
          rescue RuntimeError => e
            results[:bare_sleep] = e.message
          end
        end
        Fiber.schedule do
          sleep(0.03)
          results[:bare_sleep_alive] = sleeper.alive?
          scheduler.fiber_interrupt(sleeper, RuntimeError.new("woke"))
        end

        # 3. io_wait wakes immediately when fd is closed by another fiber.
        r, w = IO.pipe
        Fiber.schedule do
          t0 = Process.clock_gettime(Process::CLOCK_MONOTONIC)
          begin
            r.read(1)
            results[:read_closed] = :eof
          rescue IOError
            results[:read_closed] = :ioerror
          end
          results[:read_closed_elapsed] = Process.clock_gettime(Process::CLOCK_MONOTONIC) - t0
        end
        Fiber.schedule do
          sleep(0.02)
          r.close
          w.close
        end

        # 4. Cross-thread Queue#pop and process_wait.
        q = Queue.new
        Fiber.schedule { results[:queue] = q.pop }
        Thread.new { sleep(0.02); q << :from_thread }

        Fiber.schedule do
          pid = Process.spawn(RbConfig.ruby, "-e", "exit 0")
          _, status = Process.wait2(pid)
          results[:proc_status] = status.exitstatus
        end

        # 5. io_select works for both ready and timed-out IOs.
        r2, w2 = IO.pipe
        Fiber.schedule do
          results[:select_timeout] = IO.select([r2], nil, nil, 0.02)
          w2.write("x")
          ready = IO.select([r2], nil, nil, 0.5)
          results[:select_ready] = ready && ready[0] == [r2]
          r2.close
          w2.close
        end

        # 6. Non-StandardError exception in one fiber does not kill sibling fibers.
        Fiber.schedule { raise NotImplementedError, "isolated" }

        scheduler.run
      ensure
        scheduler.shutdown
        Fiber.set_scheduler(nil)
      end
    end
    assert thread.join(5.0), "IOEventScheduler thread timed out"

    assert_equal :ok, results[:timeout_default]
    assert_equal :ok, results[:timeout_custom]
    assert_equal true, results[:bare_sleep_alive]
    assert_equal "woke", results[:bare_sleep]
    assert_includes [:eof, :ioerror], results[:read_closed]
    assert_operator results[:read_closed_elapsed], :<, 0.5
    assert_equal :from_thread, results[:queue]
    assert_equal 0, results[:proc_status]
    assert_nil results[:select_timeout]
    assert_equal true, results[:select_ready]
    assert_equal 1, errors.size
    assert_instance_of NotImplementedError, errors.first
  end

  def test_reactor_with_io_event_serves_http1_http2_concurrent_streams_and_websocket
    skip "io-event gem not installed" unless io_event_available?

    app = lambda do |request, response|
      if request.websocket?
        ws = response.accept_websocket(request)
        while (msg = ws.read)
          ws.write("echo:#{msg}")
        end
      elsif request.path == "/sleep"
        sleep(0.05)
        response.deliver("slept")
      else
        response.deliver("#{request.http_version} #{request.path}")
      end
    end

    Dir.mktmpdir("tana-io-event-reactor") do |dir|
      socket = File.join(dir, "app.sock")
      config = Tana::Server::Config.new
      config.selector = :io_event
      config.goaway_delay = 0.0
      config.drain_timeout = 2.0
      server = Tana::Server::Reactor.new(app, config)
      server.listen_unix(socket)
      server.start
      begin
        assert_instance_of Tana::Server::IOEventScheduler, server.scheduler

        # HTTP/1.1 keep-alive
        raw = UNIXSocket.new(socket)
        begin
          raw.write("GET /a HTTP/1.1\r\nHost: x\r\n\r\nGET /b HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n")
          reply = raw.read
          assert_includes reply, "HTTP/1.1 /a"
          assert_includes reply, "HTTP/1.1 /b"
        ensure
          raw.close
        end

        # HTTP/2 concurrent sleeping streams finish concurrently (~0.05s, not 5 * 0.05s).
        client = Tana::Client.unix(socket, timeout: 3.0)
        client.start
        begin
          t0 = Process.clock_gettime(Process::CLOCK_MONOTONIC)
          ids = [1, 3, 5, 7, 9]
          ids.each do |id|
            client.send_headers(id, [[":method", "GET"], [":scheme", "http"], [":authority", "x"], [":path", "/sleep"]], true)
          end
          ids.each do |id|
            res = Tana::Client::Response.new
            client.send(:read_response, id, res)
            assert_equal [200, "slept"], [res.status, res.body]
          end
          elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - t0
          assert_operator elapsed, :<, 0.22
        ensure
          client.close
        end

        # WebSocket over HTTP/1.1 upgrade
        ws_sock = UNIXSocket.new(socket)
        begin
          ws_sock.write(
            "GET /ws HTTP/1.1\r\nHost: x\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n" \
            "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n\r\n",
          )
          head = ws_sock.readpartial(4096)
          assert_includes head, "HTTP/1.1 101 Switching Protocols"
          # Send masked text frame "hi"
          mask = "\x12\x34\x56\x78".b
          payload = "hi".b
          frame = "\x81\x82".b + mask
          payload.bytesize.times { |i| frame << (payload.getbyte(i) ^ mask.getbyte(i & 3)) }
          ws_sock.write(frame)
          reply_frame = ws_sock.readpartial(64)
          assert_includes reply_frame, "echo:hi"
        ensure
          ws_sock.close
        end
      ensure
        t0 = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        server.stop(2.0)
        assert_operator(Process.clock_gettime(Process::CLOCK_MONOTONIC) - t0, :<, 0.5)
      end
    end
  end

  def test_deduplicates_ready_pushes_and_updates_turns
    injected_io_event = false
    unless defined?(::IO::Event::Selector)
      injected_io_event = true
      $LOADED_FEATURES << "io/event.rb" unless $LOADED_FEATURES.include?("io/event.rb")
      stub_selector = Class.new do
        def initialize(loop_fiber)
          @loop_fiber = loop_fiber
          @ready = []
          @closed = false
        end

        def push(fiber) = @ready << fiber
        def ready? = !@ready.empty?
        def wakeup = nil
        def close = (@closed = true)
        def closed? = @closed
        def raise(fiber, exc) = fiber.transfer(exc)

        def transfer
          res = @loop_fiber.transfer
          Kernel.raise(res) if res.is_a?(Exception)
          res
        end

        def select(duration)
          sleep(duration) if @ready.empty? && duration && duration > 0
          count = @ready.size
          count.times do
            f = @ready.shift
            f.transfer if f&.alive?
          end
        end
      end
      ::IO.const_set(:Event, Module.new) unless defined?(::IO::Event)
      ::IO::Event.const_set(:Selector, stub_selector)
    end
    root = File.expand_path("../..", __dir__)
    load File.join(root, "lib/tana/server/scheduler/io_event.rb") unless defined?(Tana::Server::IOEventScheduler)

    sched = Tana::Server::IOEventScheduler.new(max_wait: 0.05)
    second_wait_elapsed = 0.0
    f1 = nil
    f1 = sched.fiber do
      sched.block(:first, 0.005)
      t0 = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      sched.block(:second, 0.06)
      second_wait_elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - t0
    end
    sched.fiber do
      sleep_until = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 0.01
      nil while Process.clock_gettime(Process::CLOCK_MONOTONIC) < sleep_until
      sched.unblock(:first, f1)
      sched.block(:helper, 0.001)
    end
    sched.run
    assert_operator second_wait_elapsed, :>=, 0.045, "duplicate @selector.push caused early spurious wakeup (#{second_wait_elapsed.round(4)}s < 0.06s)"
  ensure
    sched&.shutdown
    if injected_io_event
      Tana::Server.send(:remove_const, :IOEventScheduler) if Tana::Server.const_defined?(:IOEventScheduler, false)
      ::IO.send(:remove_const, :Event) if ::IO.const_defined?(:Event, false)
      $LOADED_FEATURES.delete("io/event.rb")
    end
  end
end
