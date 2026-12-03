require "fiber"

module Tana
  class Server
    # Pure-Ruby Fiber::Scheduler for Tana::Server::Reactor on CRuby 4.0+.
    # Uses IO.select, an intrusive min-heap timer queue with O(log N)
    # cancellation, reusable ready/select buffers, and a wakeup pipe for
    # cross-thread unblock/interrupt notifications with zero gem
    # dependencies.
    class Scheduler
      NO_ARG = Object.new.freeze

      # Cancelable monotonic deadline timer stored in an intrusive min-heap.
      class Timer
        attr_accessor :deadline, :target, :index

        def initialize(scheduler, deadline, target)
          @scheduler = scheduler
          @deadline = deadline
          @target = target
          @index = -1
        end

        def cancel!
          @scheduler.remove_timer(self) if @index >= 0
        end

        def active?
          @index >= 0
        end
      end

      attr_reader :active, :last_tick

      def initialize(max_wait: 1.0, &on_error)
        @on_error = on_error
        @failure = nil
        @thread = Thread.current
        @last_tick = now
        @max_wait = max_wait
        @loop = Fiber.current
        @active = 0
        @closed = false
        @ready_fibers = []
        @ready_args = {}
        @turns = {}
        @turn = 0
        @swap_fibers = []
        @readable = {}
        @writable = {}
        @rlist = []
        @wlist = []
        @closed_ios = []
        @exceptional = {}
        @xlist = []
        @timers = []
        @timer_pool = []
        @cross_mutex = Mutex.new
        @cross_queue = []
        @wake_r, @wake_w = IO.pipe
      end

      def block(_blocker, timeout = nil)
        fiber = Fiber.current
        timer = schedule_timer(timeout, fiber) if timeout
        @loop.transfer
      ensure
        release_timer(timer) if timer
      end

      def unblock(_blocker, fiber)
        return unless fiber.alive?

        if Thread.current == @thread
          enqueue(fiber, NO_ARG)
        else
          @cross_mutex.synchronize { @cross_queue << [fiber, NO_ARG, @turns[fiber]] }
          wakeup
        end
      end

      def fiber_interrupt(fiber, exception, &current)
        return unless fiber.alive?

        if Thread.current == @thread
          enqueue(fiber, exception) if !current || current.call
        else
          @cross_mutex.synchronize { @cross_queue << [fiber, exception, @turns[fiber], current] }
          wakeup
        end
      end

      def kernel_sleep(duration = nil)
        if duration
          fiber = Fiber.current
          timer = schedule_timer(duration, fiber)
          @loop.transfer
        else
          @loop.transfer
        end
      ensure
        release_timer(timer) if timer
      end

      def io_wait(io, events, timeout)
        fiber = Fiber.current
        want_r = (events & IO::READABLE) != 0
        want_w = (events & IO::WRITABLE) != 0
        want_x = (events & IO::PRIORITY) != 0
        add_waiter(@readable, io, fiber) if want_r
        add_waiter(@writable, io, fiber) if want_w
        add_waiter(@exceptional, io, fiber) if want_x
        timer = schedule_timer(timeout, fiber) if timeout
        result = transfer_io(fiber)
        result.is_a?(Integer) ? result : 0
      ensure
        remove_waiter(@readable, io, fiber) if want_r
        remove_waiter(@writable, io, fiber) if want_w
        remove_waiter(@exceptional, io, fiber) if want_x
        release_timer(timer) if timer
      end

      def io_select(readables, writables, exceptables, timeout)
        result = Fiber.blocking { IO.select(readables, writables, exceptables, 0) }
        return result if result || timeout == 0

        fiber = Fiber.current
        readers = readables&.map(&:to_io)
        writers = writables&.map(&:to_io)
        errors = exceptables&.map(&:to_io)
        begin
          readers&.each { |io| add_waiter(@readable, io, fiber) }
          writers&.each { |io| add_waiter(@writable, io, fiber) }
          errors&.each { |io| add_waiter(@exceptional, io, fiber) }
          timer = schedule_timer(timeout, fiber) if timeout
          transfer_io(fiber)
          Fiber.blocking { IO.select(readables, writables, exceptables, 0) }
        ensure
          readers&.each { |io| remove_waiter(@readable, io, fiber) }
          writers&.each { |io| remove_waiter(@writable, io, fiber) }
          errors&.each { |io| remove_waiter(@exceptional, io, fiber) }
          release_timer(timer) if timer
        end
      end

      def process_wait(pid, flags)
        Thread.new { Process::Status.wait(pid, flags) }.value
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
        enqueue(f, NO_ARG)
        f
      end

      def push(fiber)
        enqueue(fiber, NO_ARG) if fiber.alive?
      end

      def yield_fiber
        enqueue(Fiber.current, NO_ARG)
        @loop.transfer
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
        @wake_w.write_nonblock("x", exception: false) unless @closed
      rescue IOError, SystemCallError
        nil
      end

      def run
        while @active > 0
          @last_tick = now
          drain_cross
          drain_ready_batch
          break if @active == 0

          drain_cross
          break if @active == 0

          rlist = collect_open(@readable, @rlist)
          rlist << @wake_r
          wlist = collect_open(@writable, @wlist)

          xlist = @exceptional.empty? ? nil : collect_open(@exceptional, @xlist)
          interval = next_interval
          ready =
            begin
              IO.select(rlist, wlist, xlist, interval)
            rescue IOError, Errno::EBADF
              prune_closed
              nil
            end

          dispatch_ready_ios(ready) if ready
          drain_cross
          fire_timers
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
        # Unwind IO waits before the owner closes the descriptors.
        @turns.keys.each(&:kill) if @active > 0
        @wake_r.close unless @wake_r.closed?
        @wake_w.close unless @wake_w.closed?
      rescue IOError, SystemCallError
        nil
      end

      private

      def now
        Process.clock_gettime(Process::CLOCK_MONOTONIC)
      end

      def transfer_io(fiber)
        @loop.transfer
      rescue Exception
        # Ruby 4.1 can interrupt via a proxy while the fiber itself is queued.
        @turns[fiber] = (@turn += 1)
        @ready_args.delete(fiber)
        raise
      end

      # A timer, an unblock and I/O can complete the same wait.
      def enqueue(fiber, arg)
        previous = @ready_args[fiber]
        if previous.nil?
          @ready_fibers << fiber
        elsif previous.is_a?(Exception) || arg.equal?(NO_ARG)
          return
        elsif previous.is_a?(Integer) && arg.is_a?(Integer)
          arg |= previous
        end
        @ready_args[fiber] = arg
      end

      def schedule_timer(duration, target)
        deadline = now + duration
        timer = @timer_pool.pop
        if timer
          timer.deadline = deadline
          timer.target = target
          timer.index = -1
        else
          timer = Timer.new(self, deadline, target)
        end
        heap_push(timer)
        timer
      end

      def add_waiter(table, io, fiber)
        existing = table[io]
        if existing.nil?
          table[io] = fiber
        elsif existing.is_a?(Array)
          existing << fiber
        elsif existing != fiber
          table[io] = [existing, fiber]
        end
      end

      def remove_waiter(table, io, fiber)
        existing = table[io]
        return if existing.nil?

        if existing == fiber
          table.delete(io)
        elsif existing.is_a?(Array)
          existing.delete(fiber)
          if existing.empty?
            table.delete(io)
          elsif existing.size == 1
            table[io] = existing[0]
          end
        end
      end

      def collect_open(table, list)
        list.clear
        @closed_ios.clear
        table.each_key do |io|
          if io.closed?
            @closed_ios << io
          else
            list << io
          end
        end
        unless @closed_ios.empty?
          @closed_ios.each { |io| wake_waiters(table.delete(io), 0) }
          @closed_ios.clear
        end
        list
      end

      def prune_closed
        collect_open(@readable, @rlist)
        collect_open(@writable, @wlist)
        collect_open(@exceptional, @xlist)
      end

      def dispatch_ready_ios(ready)
        ready[0].each do |io|
          if io == @wake_r
            @wake_r.read_nonblock(64, exception: false)
          else
            wake_waiters(@readable.delete(io), IO::READABLE)
          end
        end
        ready[1].each { |io| wake_waiters(@writable.delete(io), IO::WRITABLE) }
        ready[2].each { |io| wake_waiters(@exceptional.delete(io), IO::PRIORITY) }
      end

      def wake_waiters(waiters, event)
        return unless waiters

        if waiters.is_a?(Array)
          waiters.each { |f| enqueue(f, event) if f.alive? }
        elsif waiters.alive?
          enqueue(waiters, event)
        end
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
            enqueue(item[0], item[1]) if !item[3] || item[3].call
          end
        end
      end

      def drain_ready_batch
        return if @ready_fibers.empty?

        fibers = @ready_fibers
        @ready_fibers = @swap_fibers
        @swap_fibers = fibers

        i = 0
        count = fibers.size
        while i < count
          fiber = fibers[i]
          arg = @ready_args.delete(fiber)
          i += 1
          next if arg.nil? || !fiber.alive?

          @turns[fiber] = (@turn += 1)
          if arg.equal?(NO_ARG)
            fiber.transfer
          elsif arg.is_a?(Exception)
            fiber.raise(arg)
          else
            fiber.transfer(arg)
          end
          @turns.delete(fiber) unless fiber.alive?
        end
        fibers.clear
      end

      def fire_timers
        return if @timers.empty?

        current = now
        while (top = @timers[0]) && top.deadline <= current
          heap_delete_at(0)
          target = top.target
          top.target = nil
          if target.is_a?(Fiber)
            enqueue(target, NO_ARG) if target.alive?
          elsif target
            target.call
          end
        end
      end

      def next_interval
        return 0.0 unless @ready_fibers.empty? && @cross_queue.empty?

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
