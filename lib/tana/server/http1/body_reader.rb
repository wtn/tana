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

          @chunked_in ? buffer_chunked_up_to(limit) : buffer_fixed_up_to(limit)
        end

        private

        #: (Integer) -> bool
        def buffer_fixed_up_to(limit)
          target = @body_remaining < limit ? @body_remaining : limit
          while @prebuffered.bytesize < target
            if !@buffer.empty?
              need = target - @prebuffered.bytesize
              take = @buffer.bytesize < need ? @buffer.bytesize : need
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

          while !decoder.done? && @prebuffered.bytesize < limit
            if !@buffer.empty?
              consumed = decoder.feed(@buffer)
              if consumed == @buffer.bytesize
                @buffer.clear
              elsif consumed > 0
                @buffer.bytesplice(0, consumed, HTTP2::HPACK::Block::EMPTY)
              end
              piece = decoder.take_data
              unless piece.empty?
                @prebuffered.append_as_bytes(piece)
                @body_total += piece.bytesize
                @rate_bytes += piece.bytesize
              end
              next if decoder.done? || @prebuffered.bytesize >= limit || !@buffer.empty?
            end
            got = read_more_body
            return false if got == 0
          end
          if decoder.done?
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
          while true
            result = @io.read_nonblock(16_384, @read_scratch, exception: false)
            return 0 if result.nil?

            unless result == :wait_readable
              @buffer.append_as_bytes(@read_scratch)
              return @read_scratch.bytesize
            end

            if min_rate > 0 && period > 0.0
              # Count time waiting for input across reads, excluding app work.
              start = Process.clock_gettime(Process::CLOCK_MONOTONIC)
              @io.wait_readable(period - @rate_elapsed)
              @rate_elapsed += Process.clock_gettime(Process::CLOCK_MONOTONIC) - start
              if @rate_elapsed >= period
                raise Error.new("TIMEOUT-BODY", "request body below minimum rate") if @rate_bytes < min_rate * period

                @rate_elapsed = 0.0
                @rate_bytes = 0
              end
            elsif !@io.wait_readable(@body_config.idle_timeout)
              raise Error.new("TIMEOUT-BODY", "request body idle timeout")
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
