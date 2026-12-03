require "test_helper"
require "weakref"
require "tana/server/pool"

class TestServerPool < Minitest::Test
  class Job < Tana::Transport
    attr_reader :ran, :refused

    def initialize(log, name, hold = nil)
      @log = log
      @name = name
      @hold = hold
    end

    def run
      @log << [:start, @name]
      @hold&.pop
      @log << [:end, @name]
    end

    def refuse
      @log << [:refused, @name]
    end
  end

  def setup
    @log = Queue.new
  end

  def events(count)
    Array.new(count) { @log.pop(timeout: 5) }
  end

  def test_jobs_run_on_pool_threads
    pool = Tana::Server::Pool.new(2, 4, 5.0, 30.0)
    4.times { |i| pool.submit(Job.new(@log, i)) }

    assert_equal [0, 1, 2, 3], events(8).select { |kind, _| kind == :end }.map(&:last).sort
    assert_equal 0, pool.busy
    assert_equal 0, pool.queued
    assert_operator pool.spares, :<=, 2
    pool.stop
  end

  # Two jobs that arrive before the one idle thread woke: the second
  # job gets a new thread and does not wait for the first job to end.
  def test_jobs_that_arrive_together_each_get_a_thread
    pool = Tana::Server::Pool.new(3, 4, 5.0, 30.0)
    pool.submit(Job.new(@log, :warm))
    events(2)
    sleep 0.02
    hold = Queue.new
    pool.submit(Job.new(@log, :first, hold))
    pool.submit(Job.new(@log, :second, hold))

    assert_equal [[:start, :first], [:start, :second]], events(2).sort_by { |_, name| name.to_s }
    2.times { hold << true }
    events(2)
    pool.stop
  end

  class Reader
    def initialize(log, jobs)
      @log = log
      @jobs = jobs
    end

    def read_loop
      @log << [:reading, Thread.current.thread_variable_get(:tana_role)]
      @jobs.pop
    end
  end

  def test_spare_releases_completed_readers_and_jobs
    pool = Tana::Server::Pool.new(1, 4, 5.0, 30.0)
    refs = []
    2.times do
      jobs = Queue.new
      jobs << nil
      refs << Thread.new do
        reader = Reader.new(@log, jobs)
        pool.start_reader(reader)
        WeakRef.new(reader)
      end.value
      assert_equal [[:reading, "reader"]], events(1)
      wait_for_spare(pool)
    end
    GC.start
    refs.each { |ref| refute ref.weakref_alive? }
    job_ref = Thread.new do
      job = Job.new(@log, :done)
      pool.submit(job)
      WeakRef.new(job)
    end.value
    assert_equal [[:start, :done], [:end, :done]], events(2)
    wait_for_spare(pool)
    GC.start
    refute job_ref.weakref_alive?
  ensure
    pool&.stop
  end

  def wait_for_spare(pool)
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 2
    sleep 0.001 until pool.spares == 1 || Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline
    assert_equal 1, pool.spares
  end

  def test_a_reader_gives_the_reading_to_a_spare_and_runs_its_job
    pool = Tana::Server::Pool.new(2, 4, 5.0, 30.0)
    jobs = Queue.new
    reader = Reader.new(@log, jobs)
    pool.start_reader(reader)
    assert_equal [[:reading, "reader"]], events(1)
    refute pool.take_over(reader), "no spare thread exists yet"

    pool.submit(Job.new(@log, :warm))
    events(2)
    sleep 0.02
    assert_equal 1, pool.spares
    assert pool.take_over(reader)
    assert_equal [[:reading, "reader"]], events(1)
    assert_equal 0, pool.spares

    jobs << Job.new(@log, :own)
    jobs << nil
    assert_equal [[:start, :own], [:end, :own]], events(2)
    pool.stop
  end

  def test_take_over_needs_a_free_slot
    pool = Tana::Server::Pool.new(1, 4, 5.0, 30.0)
    hold = Queue.new
    pool.submit(Job.new(@log, :warm))
    events(2)
    sleep 0.02
    pool.submit(Job.new(@log, :first, hold))
    events(1)

    refute pool.take_over(Reader.new(@log, Queue.new))
    hold << true
    events(1)
    pool.stop
  end

  def test_a_job_waits_in_the_queue_for_a_free_thread
    pool = Tana::Server::Pool.new(1, 2, 5.0, 30.0)
    hold = Queue.new
    pool.submit(Job.new(@log, :first, hold))
    assert_equal [[:start, :first]], events(1)
    pool.submit(Job.new(@log, :second))
    pool.submit(Job.new(@log, :third))

    assert_equal [1, 2], [pool.busy, pool.queued]
    hold << true
    assert_equal [[:end, :first], [:start, :second], [:end, :second], [:start, :third], [:end, :third]], events(5)
    pool.stop
  end

  def test_a_job_is_refused_when_the_queue_is_full
    pool = Tana::Server::Pool.new(1, 1, 5.0, 30.0)
    hold = Queue.new
    pool.submit(Job.new(@log, :first, hold))
    events(1)
    pool.submit(Job.new(@log, :second))
    pool.submit(Job.new(@log, :third))

    assert_equal [[:refused, :third]], events(1)
    hold << true
    assert_equal [[:end, :first], [:start, :second], [:end, :second]], events(3)
    pool.stop
  end

  def test_a_job_is_refused_after_the_queue_timeout
    pool = Tana::Server::Pool.new(1, 4, 0.05, 30.0)
    hold = Queue.new
    pool.submit(Job.new(@log, :first, hold))
    events(1)
    pool.submit(Job.new(@log, :second))
    pool.submit(Job.new(@log, :third))

    assert_equal [[:refused, :second], [:refused, :third]], events(2)
    assert_equal 0, pool.queued
    hold << true
    assert_equal [[:end, :first]], events(1)
    pool.submit(Job.new(@log, :fourth))
    assert_equal [[:start, :fourth], [:end, :fourth]], events(2)
    pool.stop
  end

  def test_stuck
    pool = Tana::Server::Pool.new(1, 1, 5.0, 0.05)
    hold = Queue.new
    pool.submit(Job.new(@log, :first, hold))
    events(1)

    refute pool.stuck?
    sleep 0.08
    assert pool.stuck?
    hold << true
    events(1)
    sleep 0.01
    refute pool.stuck?
    pool.stop
  end

  def test_stop_refuses_the_queue_and_later_jobs
    pool = Tana::Server::Pool.new(1, 4, 5.0, 30.0)
    hold = Queue.new
    pool.submit(Job.new(@log, :first, hold))
    events(1)
    pool.submit(Job.new(@log, :second))
    pool.stop
    pool.submit(Job.new(@log, :third))

    assert_equal [[:refused, :second], [:refused, :third]], events(2)
    hold << true
    assert_equal [[:end, :first]], events(1)
  end

  class FailingJob < Tana::Transport
    def run
      raise "job failure"
    end
  end

  def test_an_error_in_a_job_frees_the_thread
    pool = Tana::Server::Pool.new(1, 4, 5.0, 30.0)
    pool.submit(FailingJob.new)
    pool.submit(Job.new(@log, :next))

    assert_equal [[:start, :next], [:end, :next]], events(2)
    assert_equal 0, pool.busy
    pool.stop
  end

  def test_inline_slot_bounds_concurrency_wakes_queued_and_reports_stuck
    pool = Tana::Server::Pool.new(1, 2, 5.0, 0.05)
    worker = Tana::Server::Pool::Worker.new
    pool.register_inline(worker)

    assert pool.try_acquire_inline
    assert_equal 1, pool.busy
    refute pool.try_acquire_inline

    # A second job queues behind the inline slot.
    pool.submit(Job.new(@log, :queued))
    assert_equal 1, pool.queued

    worker.mark_started(Process.clock_gettime(Process::CLOCK_MONOTONIC) - 0.1)
    assert pool.stuck?
    worker.mark_finished
    refute pool.stuck?

    # Releasing the inline slot dispatches the queued job.
    pool.release_inline
    assert_equal [[:start, :queued], [:end, :queued]], events(2)
    assert_equal 0, pool.busy
    assert_equal 0, pool.queued

    pool.unregister_inline(worker)
    pool.stop
  end

  def test_stuck_after_zero_disables_stuck_check
    pool = Tana::Server::Pool.new(2, 8, 1.0, 0.0)
    worker = Tana::Server::Pool::Worker.new
    worker.mark_started(Process.clock_gettime(Process::CLOCK_MONOTONIC) - 10.0)
    pool.register_inline(worker)
    refute pool.stuck?, "Pool#stuck? treated stuck_after = 0.0 as immediately stuck instead of disabled"
  ensure
    pool&.stop
  end
end
