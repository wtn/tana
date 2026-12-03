require "openssl"

module Tana
  class Server
    module TLS
      # The socket of a Session over TLS: the calls the Session makes on
      # a TCP socket. One thread reads and others write, so each call
      # into the TLS library is a call that does not wait, made with
      # the mutex held, and the waits are on the TCP socket with the
      # mutex free.
      class Socket
        # Seconds of one wait for the direction the TLS library requested.
        WAIT = 1.0
        DEFAULT_WRITE_TIMEOUT = 30.0

        # ssl is the OpenSSL::SSL::SSLSocket after the handshake and raw
        # the TCP socket under it. The signature is left to inference.
        # @rbs return: void
        def initialize(ssl, raw, write_timeout = DEFAULT_WRITE_TIMEOUT)
          @ssl = ssl
          @raw = raw
          @write_timeout = write_timeout
          @closed = false
          @mutex = Mutex.new
        end

        # The bytes in buffer, :wait_readable, or nil at the end of the
        # connection. A TLS error is the end.
        def read_nonblock(size, buffer, exception: false)
          deadline = -1.0
          while true
            result = @mutex.synchronize do
              return nil if @closed

              @ssl.read_nonblock(size, exception: false)
            end
            return nil if result.nil?
            return :wait_readable if result == :wait_readable

            if result == :wait_writable
              now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
              deadline = now + @write_timeout if deadline < 0.0
              left = deadline - now
              if left <= 0.0
                close
                return nil
              end
              wait = left < WAIT ? left : WAIT
              ready = @raw.wait_writable(wait)
              if !ready && Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline
                close
                return nil
              end
            else
              buffer.replace(result)
              return buffer
            end
          end
        rescue OpenSSL::SSL::SSLError, EOFError
          nil
        end

        # The count of bytes taken, or :wait_writable/:wait_readable with
        # none taken.
        def write_nonblock(bytes, exception: false)
          written = 0
          total = bytes.bytesize
          waiting = nil
          @mutex.synchronize do
            raise IOError, "closed stream" if @closed

            while written < total
              piece = written == 0 ? bytes : bytes.byteslice(written, total - written)
              result = @ssl.write_nonblock(piece, exception: false)
              if result == :wait_writable || result == :wait_readable
                waiting = result
                break
              end

              written += result
            end
          end
          return waiting if written == 0 && total > 0 && !waiting.nil?

          written
        rescue OpenSSL::SSL::SSLError => e
          raise IOError, e.message
        end

        # Writes the bytes, waiting for the peer up to write_timeout
        # seconds per forward progress.
        def write(bytes)
          written = 0
          total = bytes.bytesize
          deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + @write_timeout
          while written < total
            piece = written == 0 ? bytes : bytes.byteslice(written, total - written)
            result = @mutex.synchronize do
              raise IOError, "closed stream" if @closed

              @ssl.write_nonblock(piece, exception: false)
            end
            if result == :wait_writable || result == :wait_readable
              left = deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
              raise IOError, "TLS write timed out" if left <= 0.0

              wait = left < WAIT ? left : WAIT
              ready = result == :wait_writable ? @raw.wait_writable(wait) : @raw.wait_readable(wait)
              raise IOError, "TLS write timed out" if !ready && Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline
            else
              written += result
              deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + @write_timeout if result > 0
            end
          end
          total
        rescue OpenSSL::SSL::SSLError => e
          raise IOError, e.message
        end

        # The TCP socket, for IO.select.
        def to_io
          @raw
        end

        def wait_readable(timeout)
          @raw.wait_readable(timeout)
        end

        #: (Float) -> bool
        def wait_writable(timeout)
          !@raw.wait_writable(timeout).nil?
        end

        def close_read
          @mutex.synchronize do
            @raw.close_read unless @closed
          end
        end

        # TLS has no half-close that the peer reads as the end of the
        # stream of one direction, so the sending side stays open until
        # close.
        def close_write
          nil
        end

        # Sends the close_notify alert when the socket takes it, and
        # closes the TCP socket.
        def close
          @mutex.synchronize do
            return nil if @closed

            @closed = true
            begin
              @ssl.close
            rescue OpenSSL::SSL::SSLError, IOError, SystemCallError
              nil
            end
            @raw.close unless @raw.closed?
          end
          nil
        end
      end
    end
  end
end
