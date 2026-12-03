require "test_helper"
require "timeout"
require "tana/server/scheduler"

class TestScheduler < Minitest::Test
  def run_fibers
    scheduler = Tana::Server::Scheduler.new
    Fiber.set_scheduler(scheduler)
    yield scheduler
    scheduler.run
  ensure
    scheduler.shutdown
    Fiber.set_scheduler(nil)
  end

  def test_select_waits_for_multiple_pipes
    IO.pipe do |r1, w1|
      IO.pipe do |r2, w2|
        run_fibers do
          Fiber.schedule do
            assert_equal [[r2], [], []], IO.select([r1, r2], nil, nil, 1)
            assert_equal [[r2], [w1], []], IO.select([r2], [w1], [], 0)
            assert_nil IO.select([r1], nil, nil, 0.01)
          end
          Fiber.schedule { w2.write("x") }
        end
      end
    end
  end

  def test_simultaneous_expiry_and_readiness_resume_once
    IO.pipe do |r, w|
      w.write("x")
      run_fibers do
        Fiber.schedule do
          assert r.wait_readable(0)
          r.read(1)
          assert r.wait_readable(1)
          assert_equal "y", r.read(1)
        end
        Fiber.schedule do
          sleep(0.01)
          w.write("y")
        end
      end
    end
  end

  def test_duplicate_unblock_does_not_end_next_wait
    events = []
    run_fibers do |scheduler|
      waiter = Fiber.schedule do
        scheduler.block(self, 1)
        sleep(0.02)
        events << :slept
      end
      Fiber.schedule do
        2.times { scheduler.unblock(self, waiter) }
        sleep(0.01)
        events << :first
      end
    end
    assert_equal [:first, :slept], events
  end

  def test_cross_thread_interrupt_wins_over_close_and_unblock
    IO.pipe do |reader, _|
      run_fibers do |scheduler|
        waiter = Fiber.schedule do
          assert_raises(IOError) { reader.wait_readable(1) }
          assert_nil IO.select(nil, nil, nil, 0.01)
        end
        Fiber.schedule do
          Fiber.blocking do
            Thread.new do
              scheduler.unblock(self, waiter)
              scheduler.fiber_interrupt(waiter, IOError.new("interrupted"))
            end.join
          end
          reader.close
        end
      end
    end
  end

  def test_close_and_pending_interrupt_do_not_reach_the_next_io_wait
    IO.pipe do |first, _|
      IO.pipe do |second, writer|
        run_fibers do |scheduler|
          waiter = Fiber.schedule do
            assert_raises(IOError) { first.wait_readable(1) }
            assert second.wait_readable(1)
            assert_equal "x", second.read_nonblock(1)
          end
          Fiber.schedule do
            scheduler.fiber_interrupt(waiter, IOError.new("previous wait"))
            first.close
            sleep(0.01)
            writer.write("x")
          end
        end
      end
    end
  end

  def test_timeout_forms_and_indefinite_sleep
    run_fibers do
      Fiber.schedule do
        assert_raises(Timeout::Error) { Timeout.timeout(0.02) { sleep } }
        assert_raises(ArgumentError) { Timeout.timeout(0.02, ArgumentError) { sleep(1) } }
      end
    end
  end

  def test_unhandled_fiber_failure_reaches_caller_after_other_fibers_run
    finished = false
    assert_raises(NotImplementedError) do
      run_fibers do
        Fiber.schedule { raise NotImplementedError }
        Fiber.schedule { finished = true }
      end
    end
    assert finished
  end

  def test_fiber_interrupt_honors_guard_block
    scheduler = Tana::Server::Scheduler.new
    interrupted = false
    sig_class = Class.new(Exception)
    target = scheduler.fiber do
      begin
        scheduler.block(:wait, 0.05)
      rescue sig_class
        interrupted = true
      end
    end
    scheduler.fiber do
      scheduler.fiber_interrupt(target, sig_class.new) { false }
    end
    scheduler.run
    refute interrupted, "Scheduler#fiber_interrupt delivered interrupt despite guard block returning false"
  ensure
    scheduler&.close
  end
end
