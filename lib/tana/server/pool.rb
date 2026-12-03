require "tana/transport"

module Tana
  class Server
    # Worker thread pool with bounded concurrency, bounded wait queue, and
    # reader-to-app handoff (a reader hands reading to a spare thread and
    # runs the request itself).
    class Pool
      CURRENT_WORKER = :tana_pool_worker

      def self.progress
        worker = Thread.current.thread_variable_get(CURRENT_WORKER)
        worker.mark_started(Process.clock_gettime(Process::CLOCK_MONOTONIC)) if worker
      end

      # Per-worker mutex/CV keeps spare wakeups off the global pool mutex.
      class Worker
        #: () -> void
        def initialize
          @mutex = Mutex.new
          @condition = ConditionVariable.new
          @reader = nil
          @job = nil
          @stopped = false
          @started_at = -1.0
        end

        #: () -> Float
        def started_at
          @mutex.synchronize { @started_at }
        end

        #: (Float) -> void
        def mark_started(time)
          @mutex.synchronize { @started_at = time }
          nil
        end

        #: () -> void
        def mark_finished
          @mutex.synchronize { @started_at = -1.0 }
          nil
        end

        def take_reader
          @mutex.synchronize do
            reader = @reader
            @reader = nil
            reader
          end
        end

        #: () -> Tana::Transport?
        def take_job
          @mutex.synchronize do
            job = @job
            @job = nil
            job
          end
        end

        #: () -> bool
        def has_work?
          @mutex.synchronize { !@reader.nil? || !@job.nil? }
        end

        # @rbs return: void
        def wake_reader(reader)
          @mutex.synchronize do
            @reader = reader
            @condition.signal
          end
        end

        #: (Tana::Transport) -> void
        def wake_job(job)
          @mutex.synchronize do
            @job = job
            @condition.signal
          end
        end

        #: () -> void
        def wake_stop
          @mutex.synchronize do
            @stopped = true
            @condition.signal
          end
        end

        #: () -> bool
        def wait
          @mutex.synchronize do
            @condition.wait(@mutex) while @reader.nil? && @job.nil? && !@stopped
            !@reader.nil? || !@job.nil?
          end
        end
      end

      THREAD_NAME = "tana".freeze
      ROLE = :tana_role
      APP = "app".freeze
      READER = "reader".freeze
      SPARE = "spare".freeze

      #: (Integer, Integer, Float, Float) -> void
      def initialize(slots, max_queue, queue_timeout, stuck_after)
        @slots = slots
        @max_queue = max_queue
        @queue_timeout = queue_timeout
        @stuck_after = stuck_after
        @mutex = Mutex.new
        @expiry = ConditionVariable.new
        @free = slots
        @jobs = []
        @deadlines = []
        @workers = []
        @spares = []
        @busy = 0
        @stopped = false
        @reaper = nil
        @app_priority = 0
        @rejected = 0
        @expired = 0
      end

      # The Thread#priority of a thread while it runs a job, -3 to 0.
      attr_accessor :app_priority #: Integer

      # Starts the reading of a connection on a thread of the pool.
      # @rbs return: void
      def start_reader(reader)
        worker = nil
        spawn = nil
        @mutex.synchronize do
          worker = @spares.pop
          if worker.nil?
            spawn = Worker.new
            spawn.wake_reader(reader)
            @workers << spawn
          end
        end
        if worker
          worker.wake_reader(reader)
        elsif spawn
          start_worker(spawn)
        end
      rescue ThreadError
        unregister_inline(spawn) if spawn
        raise
      end

      # Takes a free slot for inline execution on the caller's thread
      # (used by sequential HTTP/1.1 connections to avoid a thread hop).
      #: () -> bool
      def try_acquire_inline
        @mutex.synchronize do
          return false if @stopped || @free == 0

          @free -= 1
          @busy += 1
          true
        end
      end

      # Releases a slot taken with try_acquire_inline, handing it to a
      # queued job when one is waiting.
      #: () -> void
      def release_inline
        next_job = nil
        worker = nil
        spawn = nil
        @mutex.synchronize do
          if !@jobs.empty? && !@stopped
            @deadlines.shift
            next_job = @jobs.shift
            worker = @spares.pop
            if worker.nil?
              spawn = Worker.new
              spawn.wake_job(next_job)
              @workers << spawn
            end
          else
            @busy -= 1
            @free += 1
          end
        end
        if worker && next_job
          worker.wake_job(next_job)
        elsif spawn
          start_job(spawn)
        end
        nil
      end

      # Registers a caller-owned Worker for stuck? tracking.
      #: (Worker) -> void
      def register_inline(worker)
        @mutex.synchronize { @workers << worker }
        nil
      end

      #: (Worker) -> void
      def unregister_inline(worker)
        @mutex.synchronize { @workers.delete(worker) }
        nil
      end

      # Called by the reader of a connection that has a job ready. When
      # a slot is free and a spare thread is at hand, takes the slot,
      # gives the reading to the spare thread and returns true: the
      # calling thread then runs the job and calls done.
      # @rbs return: bool
      def take_over(reader)
        worker = nil
        @mutex.synchronize do
          return false if @stopped || @free == 0 || @spares.empty?

          @free -= 1
          @busy += 1
          worker = @spares.pop
        end
        worker.wake_reader(reader)
        true
      end

      # Runs the job on a thread of the pool, now or after a wait in the
      # queue. Calls refuse on the job when the queue is full.
      #: (Tana::Transport) -> void
      def submit(job)
        refused = false
        worker = nil
        spawn = nil
        @mutex.synchronize do
          if @stopped
            refused = true
          elsif @free > 0
            @free -= 1
            @busy += 1
            worker = @spares.pop
            if worker.nil?
              spawn = Worker.new
              spawn.wake_job(job)
              @workers << spawn
            end
          elsif @jobs.length < @max_queue
            begin
              @reaper ||= Thread.new { reap }
            rescue ThreadError
              refused = true
              next
            end
            @jobs << job
            @deadlines << now + @queue_timeout
            @expiry.signal
          else
            @rejected += 1
            refused = true
          end
        end
        if worker
          worker.wake_job(job)
        elsif spawn
          start_job(spawn)
        elsif refused
          job.refuse
        end
      end

      #: () -> Integer
      def busy
        @mutex.synchronize { @busy }
      end

      #: () -> Integer
      def queued
        @mutex.synchronize { @jobs.length }
      end

      #: () -> Integer
      def spares
        @mutex.synchronize { @spares.length }
      end

      # Jobs refused because the queue held max_queue jobs.
      #: () -> Integer
      def rejected
        @mutex.synchronize { @rejected }
      end

      # Jobs refused after queue_timeout seconds in the queue.
      #: () -> Integer
      def expired
        @mutex.synchronize { @expired }
      end

      # True when a job has made no output progress for stuck_after seconds.
      #: () -> bool
      def stuck?
        return false if @stuck_after <= 0

        limit = now - @stuck_after
        @mutex.synchronize do
          i = 0
          while i < @workers.length
            started = @workers[i].started_at
            return true if started >= 0.0 && started < limit

            i += 1
          end
          false
        end
      end

      # Refuses the queued jobs and ends the spare threads. A running
      # job runs to its end.
      #: () -> void
      def stop
        waiting = []
        spares = []
        @mutex.synchronize do
          @stopped = true
          waiting = @jobs.dup
          @jobs.clear
          @deadlines.clear
          spares = @spares.dup
          @spares.clear
          @expiry.broadcast
        end
        spares.each { |worker| worker.wake_stop }
        waiting.each { |job| job.refuse }
      end

      private

      # Keep the caller's reader out of the thread closure.
      def start_worker(worker)
        Thread.new { work(worker) }
      end

      #: (Worker) -> void
      def start_job(worker)
        start_worker(worker)
        nil
      rescue ThreadError
        @mutex.synchronize do
          @workers.delete(worker)
          @busy -= 1
          @free += 1
        end
        worker.take_job.refuse
        nil
      end

      #: () -> Float
      def now
        Process.clock_gettime(Process::CLOCK_MONOTONIC)
      end

      # The life of a thread: reads the connection it was given, runs
      # the jobs that come to it, and waits as a spare in between.
      #: (Worker) -> void
      def work(worker)
        thread = Thread.current
        thread.name = THREAD_NAME
        while true
          reader = worker.take_reader
          job = worker.take_job
          if reader
            thread.thread_variable_set(ROLE, READER)
            job = reader.read_loop
            reader = nil
          end
          if job
            while job
              begin
                run(worker, job)
                job = nil
              ensure
                if job
                  unregister_inline(worker)
                  release_inline
                end
              end
              job = finish_or_park(worker)
            end
            break unless worker.has_work?
          else
            break unless park(worker)
          end
        end
      end

      # Runs one job. The calling thread holds a slot.
      #: (Worker, Tana::Transport) -> void
      def run(worker, job)
        thread = Thread.current
        thread.thread_variable_set(ROLE, APP)
        thread.priority = @app_priority
        thread.thread_variable_set(CURRENT_WORKER, worker)
        worker.mark_started(now)
        begin
          job.run
        rescue SystemExit, SignalException
          raise
        rescue Exception
          # The job reports its own errors.
          nil
        ensure
          thread.thread_variable_set(CURRENT_WORKER, nil)
          worker.mark_finished
          thread.priority = 0
        end
      end

      # Takes the next queued job, or releases the slot and parks as a
      # spare without holding the global pool mutex across ConditionVariable#wait.
      #: (Worker) -> Tana::Transport?
      def finish_or_park(worker)
        Thread.current.thread_variable_set(ROLE, SPARE)
        parked = false
        @mutex.synchronize do
          unless @jobs.empty?
            @deadlines.shift
            return @jobs.shift
          end

          @busy -= 1
          @free += 1
          if @stopped || @spares.length >= @slots
            @workers.delete(worker)
            return nil
          end

          @spares << worker
          parked = true
        end
        if parked && !worker.wait
          @mutex.synchronize { @workers.delete(worker) }
        end
        nil
      end

      # Parks as a spare for a connection to read or a job to run.
      # False when the thread is to end: the pool stopped, or has as
      # many spares as slots.
      #: (Worker) -> bool
      def park(worker)
        Thread.current.thread_variable_set(ROLE, SPARE)
        @mutex.synchronize do
          if @stopped || @spares.length >= @slots
            @workers.delete(worker)
            return false
          end

          @spares << worker
        end
        return true if worker.wait

        @mutex.synchronize { @workers.delete(worker) }
        false
      end

      # Refuses each job that waited past its deadline.
      #: () -> void
      def reap
        while true
          expired = nil
          @mutex.synchronize do
            return if @stopped

            if @jobs.empty?
              @expiry.wait(@mutex)
            else
              left = @deadlines[0] - now
              if left > 0.0
                @expiry.wait(@mutex, left)
              else
                expired = @jobs.shift
                @deadlines.shift
                @expired += 1
              end
            end
          end
          expired&.refuse
        end
      end
    end
  end
end
