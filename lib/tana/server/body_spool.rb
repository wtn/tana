require "tana/server/spool_budget"

module Tana
  class Server
    # Spools a request body past body_buffer_limit to an unlinked
    # temporary file before the request takes an app thread, bounded by
    # server and client address limits.
    class BodySpool
      READ_CHUNK = 65_536
      TMP_FALLBACK = "/tmp".freeze
      PREFIX = "tana-body-".freeze
      SLASH = "/".freeze
      HEX_BOUND = 0x1_0000_0000

      @mutex = Mutex.new
      @sequence = 0

      #: () -> Integer
      def self.next_sequence
        @mutex.synchronize { @sequence += 1 }
      end

      # @rbs @file: File?

      #: (SpoolBudget, String) -> void
      def initialize(budget, key)
        @key = key
        @budget = budget
        @file = nil
        @size = 0
        @closed = false
      end

      #: () -> Integer
      def size
        @size
      end

      # Appends bytes to the spool file, charging the shared budget.
      # Returns false when the spool budget is full.
      #: (String) -> bool
      def write(bytes)
        len = bytes.bytesize
        return true if len == 0
        return false unless @budget.reserve(@key, len)

        begin
          file = @file
          file = open_file if file.nil?
          file.write(bytes)
          @size += len
          true
        rescue StandardError
          @budget.release(@key, len)
          raise
        end
      end

      # Rewinds for reading by the app thread.
      #: () -> void
      def rewind
        file = @file
        file.rewind unless file.nil?
        nil
      end

      # Reads the next chunk from the spool file, or nil at EOF.
      #: () -> String?
      def read
        file = @file
        return nil if file.nil?

        file.read(READ_CHUNK)
      end

      # Closes the file and releases its reserved bytes. Safe to call
      # multiple times.
      #: () -> void
      def close
        return if @closed

        @closed = true
        file = @file
        @file = nil
        if @size > 0
          @budget.release(@key, @size)
          @size = 0
        end
        file.close unless file.nil?
        nil
      rescue IOError, SystemCallError
        nil
      end

      private

      #: () -> File
      def open_file
        dir = ENV["TMPDIR"]
        dir = TMP_FALLBACK if dir.nil? || dir.empty?
        dir = dir.byteslice(0, dir.bytesize - 1) while dir.bytesize > 1 && dir.end_with?(SLASH)
        pid = Process.pid
        attempts = 0
        while true
          seq = BodySpool.next_sequence
          path = "#{dir}/#{PREFIX}#{pid}-#{seq}-#{rand(HEX_BOUND).to_s(16)}"
          begin
            file = File.open(path, File::RDWR | File::CREAT | File::EXCL | File::BINARY, 0o600)
            file.binmode
            begin
              File.unlink(path)
            rescue SystemCallError
              file.close
              raise
            end
            @file = file
            return file
          rescue Errno::EEXIST
            attempts += 1
            raise if attempts >= 64
          end
        end
      end
    end
  end
end
