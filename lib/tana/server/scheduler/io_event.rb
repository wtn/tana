require "fiber"
require "io/event"
require "tana/server/scheduler"

module Tana
  class Server
    # Optional Fiber::Scheduler backed by the `io-event` gem
    # (kqueue on macOS/BSD, epoll/io_uring on Linux). Loaded only when
    # `io-event` is installed and Config#selector is :auto or :io_event.
    class IOEventScheduler
      class Wait
        attr_accessor :deadline, :fiber, :previous, :following
      end

      attr_reader :active, :last_tick

      def initialize(max_wait: 1.0, &on_error)
        @on_error = on_error
        @failure = nil
        @thread = Thread.current
        @last_tick = now
        @max_wait = max_wait
        @selector = IO::Event::Selector.new(Fiber.current)
        @active = 0
        @closed = false
        @queued = {}
        @turns = {}
        @turn = 0
        @interrupts = []
        @timers = []
        @timer_pool = []
        @first_wait = @last_wait = nil
        @wait_pool = []
        @cross_mutex = Mutex.new
        @cross_queue = []
      end

      def block(_blocker, timeout = nil)
        fiber = Fiber.current
        timer = schedule_timer(timeout, fiber) if timeout
        @selector.transfer
      ensure
        resumed
        release_timer(timer) if timer
      end

      def unblock(_blocker, fiber)
        return unless fiber.alive?

        if Thread.current == @thread
          push(fiber)
        else
          @cross_mutex.synchronize { @cross_queue << [fiber, nil, @turns[fiber]] }
          wakeup
        end
      end

      def fiber_interrupt(fiber, exception, &current)
        return unless fiber.alive?

        if Thread.current == @thread
          @interrupts << [fiber, exception, current]
        else
          @cross_mutex.synchronize { @cross_queue << [fiber, exception, @turns[fiber], current] }
          wakeup
        end
      end

      def kernel_sleep(duration = nil)
        if duration
          fiber = Fiber.current
          timer = schedule_timer(duration, fiber)
          @selector.transfer
        else
          @selector.transfer
        end
      ensure
        resumed
        release_timer(timer) if timer
      end

      def io_wait(io, events, timeout)
        fiber = Fiber.current
        if timeout
          deadline = now + timeout
          if @last_wait && deadline < @last_wait.deadline
            timer = schedule_at(deadline, fiber)
          else
            wait = append_wait(deadline, fiber)
          end
        end
        result = @selector.io_wait(fiber, io, events)
        result.is_a?(Integer) ? result : 0
      ensure
        resumed
        if wait
          unlink_wait(wait) if wait.fiber
          @wait_pool << wait if @wait_pool.size < 256
        elsif timer
          release_timer(timer)
        end
      end

      def io_select(readables, writables, exceptables, timeout)
        result = Fiber.blocking { IO.select(readables, writables, exceptables, 0) }
        return result if result || timeout == 0

        if writables.nil? && exceptables.nil? && readables && readables.size == 1
          io_wait(readables[0].to_io, IO::READABLE, timeout)
          return Fiber.blocking { IO.select(readables, nil, nil, 0) }
        end
        if readables.nil? && exceptables.nil? && writables && writables.size == 1
          io_wait(writables[0].to_io, IO::WRITABLE, timeout)
          return Fiber.blocking { IO.select(nil, writables, nil, 0) }
        end

        Thread.new { IO.select(readables, writables, exceptables, timeout) }.value
      end

      def process_wait(pid, flags)
        @selector.process_wait(Fiber.current, pid, flags)
      end

      def timeout_after(duration, exception_class, *exception_arguments, &block)
        fiber = Fiber.current
        exception = exception_class.exception(*exception_arguments)
        timer = after(duration) { fiber_interrupt(fiber, exception) }
        yield duration
      ensure
        resumed
        release_timer(timer) if timer
      end

      def fiber(&block)
        @active += 1
        f = Fiber.new(blocking: false) do
          resumed
          begin
            block.call
          rescue SystemExit, SignalException
            raise
          rescue Exception => error
            if @on_error
              begin
                @on_error.call(error)
              rescue StandardError, ScriptError
                # A broken hook must not end the event loop.
                nil
              end
            else
              @failure ||= error
            end
          ensure
            @turns.delete(Fiber.current)
            @active -= 1
          end
        end
        push(f)
        f
      end

      def push(fiber)
        return unless fiber.alive? && !@queued[fiber]

        @queued[fiber] = true
        @selector.push(fiber)
      end

      def resumed
        @queued.delete(Fiber.current)
        @turns[Fiber.current] = (@turn += 1)
      end

      def yield_fiber
        @selector.yield
      ensure
        resumed
      end

      def after(duration, &block)
        schedule_timer(duration, block)
      end

      def remove_timer(timer)
        idx = timer.index
        return if idx < 0

        heap_delete_at(idx)
        timer.target = nil
      end

      def release_timer(timer)
        idx = timer.index
        heap_delete_at(idx) if idx >= 0
        timer.target = nil
        @timer_pool << timer if @timer_pool.size < 256
      end

      # Schedules a callback to run on the reactor thread.
      def post(&block)
        if Thread.current == @thread
          block.call
        else
          @cross_mutex.synchronize { @cross_queue << [:post, block] }
          wakeup
        end
      end

      # Thread-safe wakeup for cross-thread notifications.
      def wakeup
        @selector.wakeup unless @closed
      rescue IOError, SystemCallError
        nil
      end

      def run
        run_loop if @active > 0
        failure = @failure
        @failure = nil
        raise failure if failure
      end

      def close
        return if @closed

        run unless $!
        shutdown
      end

      def shutdown
        return if @closed

        @closed = true
        @turns.keys.each(&:kill) if @active > 0
        @selector.close unless @selector.closed?
      rescue IOError, SystemCallError
        nil
      end

      private

      def run_loop
        while true
          @last_tick = now
          drain_cross
          drain_interrupts
          fire_timers
          drain_interrupts
          break if @active == 0

          @selector.select(next_interval)
        end
      end

      def now
        Process.clock_gettime(Process::CLOCK_MONOTONIC)
      end

      def raise_interrupt(target, exception)
        if target.is_a?(Fiber)
          @selector.raise(target, exception)
        else
          target.raise(exception)
        end
      end

      def drain_interrupts
        return if @interrupts.empty?

        batch = @interrupts
        @interrupts = []
        batch.each do |fiber, exception, current|
          raise_interrupt(fiber, exception) if fiber.alive? && (!current || current.call)
        end
      end

      # Equal timeouts produce ordered deadlines. Readiness removes a wait
      # from anywhere in this list without rebalancing the timer heap.
      def append_wait(deadline, fiber)
        wait = @wait_pool.pop || Wait.new
        wait.deadline = deadline
        wait.fiber = fiber
        wait.previous = @last_wait
        if @last_wait
          @last_wait.following = wait
        else
          @first_wait = wait
        end
        @last_wait = wait
      end

      def unlink_wait(wait)
        previous = wait.previous
        following = wait.following
        if previous
          previous.following = following
        else
          @first_wait = following
        end
        if following
          following.previous = previous
        else
          @last_wait = previous
        end
        wait.previous = wait.following = wait.fiber = nil
      end

      def schedule_timer(duration, target)
        schedule_at(now + duration, target)
      end

      def schedule_at(deadline, target)
        timer = @timer_pool.pop
        if timer
          timer.deadline = deadline
          timer.target = target
          timer.index = -1
        else
          timer = Scheduler::Timer.new(self, deadline, target)
        end
        heap_push(timer)
        timer
      end

      def drain_cross
        return if @cross_queue.empty?

        batch = nil
        @cross_mutex.synchronize do
          return if @cross_queue.empty?

          batch = @cross_queue
          @cross_queue = []
        end
        batch.each do |item|
          if item[0] == :post
            fiber(&item[1])
          elsif item[0].alive? && @turns[item[0]] == item[2]
            if item[1].nil?
              push(item[0])
            else
              raise_interrupt(item[0], item[1]) if !item[3] || item[3].call
            end
          end
        end
      end

      def next_timer
        top = @timers[0]
        return @first_wait if @first_wait && (!top || @first_wait.deadline < top.deadline)

        top
      end

      def fire_timers
        return if @timers.empty? && !@first_wait

        current = now
        while (top = next_timer) && top.deadline <= current
          if top.equal?(@first_wait)
            target = top.fiber
            unlink_wait(top)
          else
            heap_delete_at(0)
            target = top.target
            top.target = nil
          end
          if target.is_a?(Fiber)
            push(target)
          elsif target
            target.call
          end
        end
      end

      def next_interval
        return 0.0 unless @cross_queue.empty? && @interrupts.empty?
        return 0.0 if @selector.ready?

        top = next_timer
        return @max_wait if top.nil?

        diff = top.deadline - now
        return @max_wait if diff > @max_wait

        diff > 0.0 ? diff : 0.0
      end

      def heap_push(timer)
        i = @timers.size
        @timers << timer
        sift_up(i)
      end

      def heap_delete_at(idx)
        removed = @timers[idx]
        removed.index = -1
        last = @timers.pop
        if idx < @timers.size
          @timers[idx] = last
          last.index = idx
          if idx > 0 && last.deadline < @timers[(idx - 1) >> 1].deadline
            sift_up(idx)
          else
            sift_down(idx)
          end
        end
        removed
      end

      def sift_up(i)
        timer = @timers[i]
        deadline = timer.deadline
        while i > 0
          parent_idx = (i - 1) >> 1
          parent = @timers[parent_idx]
          break if parent.deadline <= deadline

          @timers[i] = parent
          parent.index = i
          i = parent_idx
        end
        @timers[i] = timer
        timer.index = i
      end

      def sift_down(i)
        size = @timers.size
        timer = @timers[i]
        deadline = timer.deadline
        while true
          left = (i << 1) + 1
          break if left >= size

          right = left + 1
          smallest = (right < size && @timers[right].deadline < @timers[left].deadline) ? right : left
          child = @timers[smallest]
          break if deadline <= child.deadline

          @timers[i] = child
          child.index = i
          i = smallest
        end
        @timers[i] = timer
        timer.index = i
      end
    end
  end
end
