require "openssl"
require "tana/server/write_budget"

module Tana
  class Server
    module TLS
      # The socket of a Session over TLS: the calls the Session makes on
      # a TCP socket. One thread reads and others write, so each call
      # into the TLS library is a call that does not wait, made with
      # the mutex held, and the waits are on the TCP socket with the
      # mutex free.
      class Socket
        include WriteBudget

        # Seconds of one wait for the direction the TLS library requested.
        WAIT = 1.0
        DEFAULT_WRITE_TIMEOUT = 30.0

        attr_writer :registry

        # ssl is the OpenSSL::SSL::SSLSocket after the handshake and raw
        # the TCP socket under it. The signature is left to inference.
        # @rbs return: void
        def initialize(ssl, raw, write_timeout = DEFAULT_WRITE_TIMEOUT)
          @ssl = ssl
          @io = raw
          @write_timeout = write_timeout
          @write_wait = 0.0
          @closed = false
          @read_closed = false
          @mutex = Mutex.new
        end

        def alpn_protocol
          @ssl.alpn_protocol
        end

        # The bytes in buffer, :wait_readable, or nil at the end of the
        # connection. A TLS error is the end.
        def read_nonblock(size, buffer, exception: false)
          deadline = -1.0
          while true
            result = @mutex.synchronize do
              return nil if @closed || @read_closed

              @ssl.read_nonblock(size, buffer, exception: false)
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
              ready = @io.wait_writable(wait)
              if !ready && Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline
                close
                return nil
              end
            else
              return buffer
            end
          end
        rescue OpenSSL::SSL::SSLError, EOFError
          nil
        end

        # The count of bytes taken, or :wait_writable/:wait_readable with
        # none taken.
        def write_nonblock(bytes, exception: false)
          @mutex.synchronize do
            raise IOError, "closed stream" if @closed

            # OpenSSL requires the same bytes and length on a retry.
            pending = @retry_piece
            if pending && !bytes.start_with?(pending)
              raise IOError, "cannot replace a partial TLS write" if @retry_partial

              result = @ssl.write_nonblock(pending, exception: false)
              return result if result == :wait_writable || result == :wait_readable
              raise IOError, "incomplete TLS record" if result != pending.bytesize

              @retry_piece = nil
              pending = nil
            end
            piece = pending || (bytes.bytesize > 16_384 ? bytes.byteslice(0, 16_384) : bytes)
            result = @ssl.write_nonblock(piece, exception: false)
            if result == :wait_writable || result == :wait_readable
              unless @retry_piece
                @retry_piece = piece.dup
                @retry_partial = bytes.bytesize > piece.bytesize
              end
            else
              @retry_piece = nil
              @retry_partial = false
            end
            result
          end
        rescue OpenSSL::SSL::SSLError => e
          raise IOError, e.message
        end

        def write_socket
          self
        end
        private :write_socket

        def write(bytes)
          complete = write_to_socket(bytes, @write_timeout)
          raise IOError, "TLS write timed out" unless complete

          bytes.bytesize
        end

        # The TCP socket, for IO.select.
        def to_io
          @io
        end

        #: (Float?) -> bool
        def wait_readable(timeout)
          !@io.wait_readable(timeout).nil?
        end

        #: (Float) -> bool
        def wait_writable(timeout)
          !@io.wait_writable(timeout).nil?
        end

        def close_read
          @mutex.synchronize do
            # A local EOF looks like a truncated TLS record to OpenSSL.
            @read_closed = true
            @io.close_read unless @closed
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
            @io.close unless @io.closed?
          end
          nil
        ensure
          @registry&.remove(self)
        end
      end
    end
  end
end
