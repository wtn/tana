require "fiber"
require "io/event"
require "tana/server/scheduler"

module Tana
  class Server
    # Optional Fiber::Scheduler backed by the `io-event` gem
    # (kqueue on macOS/BSD, epoll/io_uring on Linux). Loaded only when
    # `io-event` is installed and Config#selector is :auto or :io_event.
    class IOEventScheduler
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
        @turns = {}
        @turn = 0
        @interrupts = []
        @timers = []
        @timer_pool = []
        @cross_mutex = Mutex.new
        @cross_queue = []
      end

      def block(_blocker, timeout = nil)
        fiber = Fiber.current
        timer = schedule_timer(timeout, fiber) if timeout
        @selector.transfer
      ensure
        release_timer(timer) if timer
      end

      def unblock(_blocker, fiber)
        return unless fiber.alive?

        if Thread.current == @thread
          @selector.push(fiber)
        else
          @cross_mutex.synchronize { @cross_queue << [fiber, nil, @turns[fiber]] }
          wakeup
        end
      end

      def fiber_interrupt(fiber, exception)
        return unless fiber.alive?

        if Thread.current == @thread
          @interrupts << [fiber, exception]
        else
          @cross_mutex.synchronize { @cross_queue << [fiber, exception, @turns[fiber]] }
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
        release_timer(timer) if timer
      end

      def io_wait(io, events, timeout)
        fiber = Fiber.current
        timer = schedule_timer(timeout, fiber) if timeout
        result = @selector.io_wait(fiber, io, events)
        result.is_a?(Integer) ? result : 0
      ensure
        release_timer(timer) if timer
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
        release_timer(timer) if timer
      end

      def fiber(&block)
        @active += 1
        f = Fiber.new(blocking: false) do
          @turns[Fiber.current] = (@turn += 1)
          begin
            block.call
          rescue StandardError, ScriptError, SystemStackError => error
            if @on_error
              @on_error.call(error)
            else
              @failure ||= error
            end
          ensure
            @turns.delete(Fiber.current)
            @active -= 1
          end
        end
        @selector.push(f)
        f
      end

      def push(fiber)
        @selector.push(fiber) if fiber.alive?
      end

      def yield_fiber
        @selector.yield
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
        while @active > 0
          @last_tick = now
          drain_cross
          drain_interrupts
          fire_timers
          drain_interrupts
          break if @active == 0

          interval = next_interval
          @selector.select(interval)
          drain_cross
          drain_interrupts
          fire_timers
          drain_interrupts
        end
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

      def now
        Process.clock_gettime(Process::CLOCK_MONOTONIC)
      end

      def drain_interrupts
        return if @interrupts.empty?

        batch = @interrupts
        @interrupts = []
        batch.each do |fiber, exception|
          @selector.raise(fiber, exception) if fiber.alive?
        end
      end

      def schedule_timer(duration, target)
        deadline = now + duration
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
              @selector.push(item[0])
            else
              @selector.raise(item[0], item[1])
            end
          end
        end
      end

      def fire_timers
        return if @timers.empty?

        current = now
        while (top = @timers[0]) && top.deadline <= current
          heap_delete_at(0)
          target = top.target
          top.target = nil
          if target.is_a?(Fiber)
            @selector.push(target) if target.alive?
          elsif target
            target.call
          end
        end
      end

      def next_interval
        return 0.0 unless @cross_queue.empty? && @interrupts.empty?
        return 0.0 if @selector.ready?

        top = @timers[0]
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
