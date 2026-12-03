module Tana
  class Server
    module WriteBudget
      # One KiB restores one second of blocked time. Credit cannot accumulate.
      #: (Float, Integer) -> Float
      def self.credit(waited, bytes)
        remaining = waited - bytes / 1024.0
        remaining > 0.0 ? remaining : 0.0
      end

      # The bytes from offset in storage of their own size, for a tail
      # kept while the client does not read.
      #: (String, Integer) -> String
      def self.tail(bytes, offset)
        size = bytes.bytesize - offset
        tail = String.new(encoding: Encoding::BINARY, capacity: size)
        tail.append_as_bytes(bytes.byteslice(offset, size)) if size > 0
        tail
      end

      private

      #: () -> Float
      def write_clock
        Process.clock_gettime(Process::CLOCK_MONOTONIC)
      end

      def check_write_cancelled
        nil
      end

      # Called after each wait for the socket, and with 0.0 before the
      # first one of a write.
      #: (Float, Integer) -> void
      def write_blocked(_seconds, _offset)
        nil
      end

      def write_socket
        @io
      end

      # Charge only socket waits, including waits across successive writes.
      #: (String, Float) -> bool
      def write_to_socket(bytes, timeout)
        socket = write_socket
        total = bytes.bytesize
        offset = 0
        blocked = false
        while offset < total
          piece = offset == 0 ? bytes : bytes.byteslice(offset, total - offset)
          result = socket.write_nonblock(piece, exception: false)
          if result == :wait_writable || result == :wait_readable
            check_write_cancelled
            left = timeout - @write_wait
            return false if left <= 0.0

            wait = left < 1.0 ? left : 1.0
            write_blocked(0.0, offset) unless blocked
            blocked = true
            start = write_clock
            result == :wait_readable ? @io.wait_readable(wait) : @io.wait_writable(wait)
            seconds = write_clock - start
            @write_wait += seconds
            write_blocked(seconds, offset)
            check_write_cancelled
            return false if @write_wait >= timeout
          else
            written = Integer(result)
            offset += written
            @write_wait = WriteBudget.credit(@write_wait, written) if @write_wait > 0.0
            check_write_cancelled if offset < total
          end
        end
        true
      end
    end
  end
end
