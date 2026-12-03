require "tana/error"
require "tana/http2/hpack/block"

module Tana
  class Server
    module HTTP1
      module BodyReader
        #: () -> bool
        def buffer_initial_body
          return true if @body_complete || @websocket

          @rate_elapsed = 0.0
          @rate_bytes = 0
          limit = @body_config.body_buffer_limit
          return true if limit <= 0

          return buffer_chunked_up_to(limit) if @chunked_in
          return false unless buffer_fixed_up_to(limit)
          return true if @body_complete || @body_config.stream_request_bodies

          spool = start_spool
          return false unless spool_fixed(spool)

          rewind_spool(spool)
          true
        end

        private

        #: (Integer) -> void
        def reserve_prebuffered(bytes)
          return if bytes <= 0
          @body_key ||= @body_budget.client_key(@connection.peer_address, @fields, @connection.tls_verified, @connection.proxy_protocol)
          unless @body_budget.reserve(@body_key, bytes)
            release_prebuffered
            raise Error.new("LIMIT-BODY-BUFFER", "request body buffer budget exceeded")
          end
          @prebuffered_reserved += bytes
          nil
        end

        #: (BodySpool, String) -> void
        def write_spool(spool, bytes)
          raise Error.new("LIMIT-BODY-SPOOL", "request body spool budget exceeded") unless spool.write(bytes)
        rescue SystemCallError, IOError => e
          @server.error(e, "body spool")
          raise Error.new("LIMIT-BODY-SPOOL", "request body spool write failed")
        end

        #: (BodySpool) -> void
        def rewind_spool(spool)
          spool.rewind
        rescue SystemCallError, IOError => e
          @server.error(e, "body spool")
          raise Error.new("LIMIT-BODY-SPOOL", "request body spool rewind failed")
        end

        #: () -> BodySpool
        def start_spool
          key = @spool_budget.client_key(@connection.peer_address, @fields, @connection.tls_verified, @connection.proxy_protocol)
          spool = BodySpool.new(@spool_budget, key)
          @spool = spool
          unless @prebuffered.empty?
            write_spool(spool, @prebuffered)
            release_prebuffered
          end
          spool
        end

        #: (BodySpool) -> bool
        def spool_fixed(spool)
          while @body_remaining > 0
            if !@buffer.empty?
              take = @buffer.bytesize < @body_remaining ? @buffer.bytesize : @body_remaining
              piece = take == @buffer.bytesize ? @buffer : @buffer.byteslice(0, take)
              write_spool(spool, piece)
              if take == @buffer.bytesize
                @buffer.clear
              else
                @buffer.bytesplice(0, take, HTTP2::HPACK::Block::EMPTY)
              end
              @body_remaining -= take
              @body_total += take
              @rate_bytes += take
              next
            end
            got = read_more_body
            return false if got == 0
          end
          @body_complete = true
          true
        end

        #: (Integer) -> bool
        def buffer_fixed_up_to(limit)
          target = @body_remaining < limit ? @body_remaining : limit
          while @prebuffered.bytesize < target
            if !@buffer.empty?
              need = target - @prebuffered.bytesize
              take = @buffer.bytesize < need ? @buffer.bytesize : need
              reserve_prebuffered(take)
              @prebuffered.bytesplice(@prebuffered.bytesize, 0, @buffer, 0, take)
              if take == @buffer.bytesize
                @buffer.clear
              else
                @buffer.bytesplice(0, take, HTTP2::HPACK::Block::EMPTY)
              end
              @body_remaining -= take
              @body_total += take
              @rate_bytes += take
              next
            end
            got = read_more_body
            return false if got == 0
          end
          @body_complete = true if @body_remaining == 0
          true
        end

        #: (Integer) -> bool
        def buffer_chunked_up_to(limit)
          decoder = @chunked_decoder
          return true if decoder.nil?

          streaming = @body_config.stream_request_bodies
          until decoder.done?
            if !@buffer.empty?
              consumed = decoder.feed(@buffer)
              if consumed == @buffer.bytesize
                @buffer.clear
              elsif consumed > 0
                @buffer.bytesplice(0, consumed, HTTP2::HPACK::Block::EMPTY)
              end
              piece = decoder.take_data
              unless piece.empty?
                if !streaming && @body_total + piece.bytesize > limit
                  spool = @spool || start_spool
                  write_spool(spool, piece)
                else
                  reserve_prebuffered(piece.bytesize)
                  @prebuffered.append_as_bytes(piece)
                end
                @body_total += piece.bytesize
                @rate_bytes += piece.bytesize
              end
              break if streaming && @prebuffered.bytesize >= limit
              next if decoder.done? || !@buffer.empty?
            end
            got = read_more_body
            return false if got == 0
          end
          if decoder.done?
            spool = @spool
            rewind_spool(spool) unless spool.nil?
            @body_complete = true
            @request_trailers = decoder.trailers
          end
          true
        end

        #: () -> String?
        def read_fixed_step
          while @body_remaining > 0
            unless @buffer.empty?
              take = @buffer.bytesize < @body_remaining ? @buffer.bytesize : @body_remaining
              out = @buffer.byteslice(0, take)
              if take == @buffer.bytesize
                @buffer.clear
              else
                @buffer.bytesplice(0, take, HTTP2::HPACK::Block::EMPTY)
              end
              @body_remaining -= take
              @body_total += take
              @rate_bytes += take
              @body_complete = true if @body_remaining == 0
              return out
            end
            got = read_more_body
            if got == 0
              @keep_alive = false
              raise Error.new("STREAM-CANCELLED", "unexpected EOF in request body")
            end
          end
          @body_complete = true
          nil
        end

        #: () -> String?
        def read_chunked_step
          decoder = @chunked_decoder
          return nil if decoder.nil?

          while !decoder.done?
            unless @buffer.empty?
              consumed = decoder.feed(@buffer)
              if consumed == @buffer.bytesize
                @buffer.clear
              elsif consumed > 0
                @buffer.bytesplice(0, consumed, HTTP2::HPACK::Block::EMPTY)
              end
              piece = decoder.take_data
              if decoder.done?
                @body_complete = true
                @request_trailers = decoder.trailers
              end
              unless piece.empty?
                @body_total += piece.bytesize
                @rate_bytes += piece.bytesize
                return piece
              end
              return nil if decoder.done?
            end
            got = read_more_body
            if got == 0
              @keep_alive = false
              raise Error.new("STREAM-CANCELLED", "unexpected EOF in chunked body")
            end
          end
          @body_complete = true
          @request_trailers = decoder.trailers
          nil
        end

        #: () -> Integer
        def read_more_body
          min_rate = @body_config.min_body_rate
          period = @body_config.body_rate_period
          timeout = @body_config.body_timeout
          deadline = @started_at + timeout
          idle_deadline = -1.0
          while true
            remaining = deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
            raise Error.new("TIMEOUT-BODY", "request body timed out") if timeout > 0.0 && remaining <= 0.0

            result = @io.read_nonblock(16_384, @read_scratch, exception: false)
            return 0 if result.nil?

            unless result == :wait_readable
              @buffer.append_as_bytes(@read_scratch)
              return @read_scratch.bytesize
            end

            if min_rate > 0 && period > 0.0
              # Count time waiting for input across reads, excluding app work.
              wait = period - @rate_elapsed
              wait = remaining if timeout > 0.0 && remaining < wait
              if wait > 0.0
                start = Process.clock_gettime(Process::CLOCK_MONOTONIC)
                @io.wait_readable(wait)
                @rate_elapsed += Process.clock_gettime(Process::CLOCK_MONOTONIC) - start
              end
              if @rate_elapsed >= period
                raise Error.new("TIMEOUT-BODY", "request body below minimum rate") if @rate_bytes < min_rate * period

                @rate_elapsed = 0.0
                @rate_bytes = 0
              end
            else
              now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
              idle_deadline = now + @body_config.idle_timeout if idle_deadline < 0.0
              left = idle_deadline - now
              left = remaining if timeout > 0.0 && remaining < left
              raise Error.new("TIMEOUT-BODY", "request body idle timeout") if left <= 0.0

              unless @io.wait_readable(left)
                raise Error.new("TIMEOUT-BODY", "request body idle timeout") if Process.clock_gettime(Process::CLOCK_MONOTONIC) >= idle_deadline
              end
            end
            raise Error.new("STREAM-CANCELLED", "the connection is closed") if cancelled?
          end
        rescue IOError, SystemCallError
          0
        end
      end
    end
  end
end
