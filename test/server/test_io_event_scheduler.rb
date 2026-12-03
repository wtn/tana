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
end
