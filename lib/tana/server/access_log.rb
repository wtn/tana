module Tana
  class Server
    # Writes one line per request to an IO, on its own thread, so an app
    # thread does not wait for the write. Lines past max_queue are
    # dropped to bound memory. Set as Config#access_log.
    class AccessLog
      DEFAULT_MAX_QUEUE = 4096

      attr_reader :max_queue #: Integer

      # Normalizes a config.access_log value (true, :json, IO, file path, or
      # an object responding to #log) into [logger, owned].
      def self.build(target, default_io: $stdout)
        return [nil, false] if target.nil? || target == false
        return [new(default_io), true] if target == true || target == :json || target == :logfmt
        return [new(File.open(target, "a", 0o600), close_io: true), true] if target.is_a?(String)
        return [target, false] if target.respond_to?(:log)
        return [new(target), true] if target.respond_to?(:write)

        raise ArgumentError, "invalid access_log #{target.inspect} (expected true, :json, IO, path, or object responding to #log)"
      end

      # @rbs return: void
      def initialize(io, max_queue: DEFAULT_MAX_QUEUE, close_io: false)
        @io = io
        @close_io = close_io
        @max_queue = max_queue
        @mutex = Mutex.new
        @not_empty = ConditionVariable.new
        @lines = []
        @closed = false
        @dropped = 0
        @pid = Process.pid
        @thread = Thread.new { write_loop }
      end

      # Enqueues line for writing. Returns false and counts the drop
      # when closed or at max_queue.
      #: (String) -> bool
      def log(line)
        @mutex.synchronize do
          return false if @closed
          if @pid != Process.pid
            @lines.clear
            @not_empty = ConditionVariable.new
            @pid = Process.pid
            @thread = Thread.new { write_loop }
          end
          if @max_queue > 0 && @lines.length >= @max_queue
            @dropped += 1
            return false
          end

          @lines << line
          @not_empty.signal if @lines.length == 1
          true
        end
      end

      #: () -> Integer
      def dropped
        @mutex.synchronize { @dropped }
      end

      # Writes the queued lines and ends the thread.
      #: () -> void
      def close
        @mutex.synchronize do
          return if @closed

          @closed = true
          @not_empty.broadcast
        end
        @thread.join
        @io.close if @close_io && !@io.closed?
        nil
      end

      private

      #: () -> void
      def write_loop
        while true
          batch = nil
          @mutex.synchronize do
            @not_empty.wait(@mutex) while @lines.empty? && !@closed
            unless @lines.empty?
              batch = @lines
              @lines = []
            end
          end
          break if batch.nil?

          i = 0
          while i < batch.length
            @io.write(batch[i])
            i += 1
          end
          @io.flush
        end
        @io.flush
      rescue IOError, SystemCallError
        @mutex.synchronize { @closed = true }
      end
    end
  end
end
