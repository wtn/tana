require "tana/server/pending_headers"
require "tana/http2/frame"

module Tana
  class Server
    # The threaded session holds its mutex while calling these methods.
    module SessionTimeouts
      PING = "tanaping".freeze

      private

      # Half-closes after a connection-error GOAWAY so the peer can read it.
      #: () -> void
      def linger
        @io.close_write
        stop = now + @config.linger_timeout
        buffer = HTTP2::HPACK::Block::EMPTY_BINARY.dup
        while (left = stop - now) > 0 && @io.wait_readable(left)
          result = @io.read_nonblock(16_384, buffer, exception: false)
          break if result.nil?
        end
      rescue IOError, SystemCallError
        nil
      end

      # Earliest engine or session deadline, or -1.0.
      #: () -> Float
      def next_deadline
        deadline = @engine.next_deadline
        deadline = earlier(deadline, @started_at + @config.preface_timeout) unless @engine.ready?
        if @transports.empty?
          deadline = earlier(deadline, @last_active + @config.idle_timeout)
        elsif @ping_deadline >= 0.0
          deadline = earlier(deadline, @ping_deadline)
        else
          deadline = earlier(deadline, @last_input + @config.ping_interval) if @config.ping_interval > 0
          deadline = earlier(deadline, now + @config.idle_timeout)
        end
        deadline = earlier(deadline, @held[0].queued_at + @config.queue_timeout) unless @held.empty?
        rate = @config.min_body_rate > 0 && @config.body_rate_period > 0.0
        if rate || @config.body_timeout > 0.0
          @transports.each_value do |transport|
            next unless transport.awaiting_body?

            deadline = earlier(deadline, transport.started_at + @config.body_timeout) if @config.body_timeout > 0.0
            deadline = earlier(deadline, transport.rate_mark + @config.body_rate_period) if rate
          end
        end
        deadline
      end

      #: (Float, Float) -> Float
      def earlier(deadline, other)
        deadline < 0.0 || other < deadline ? other : deadline
      end

      #: (Float) -> void
      def timeouts(time)
        return if @engine.closed?

        if !@engine.ready? && time >= @started_at + @config.preface_timeout
          timed_out("preface", "no connection preface within #{@config.preface_timeout} seconds")
        elsif @transports.empty?
          if time >= @last_active + @config.idle_timeout && !@draining
            @counters.count("timeout.idle")
            @draining = true
            @engine.goaway_final
          end
        elsif @ping_deadline >= 0.0
          timed_out("ping", "no input within #{@config.ping_timeout} seconds of a PING") if time >= @ping_deadline
        elsif @config.ping_interval > 0 && time >= @last_input + @config.ping_interval
          @engine.send_ping(PING)
          @ping_deadline = time + @config.ping_timeout
        end
        body_timeouts(time) unless @closing
      end

      #: (String, String) -> void
      def timed_out(name, message)
        @counters.count("timeout.#{name}")
        @engine.close(HTTP2::Frame::NO_ERROR, message)
        @closing = true
      end

      # Unread chunks after dispatch mean the app is holding up the upload.
      #: (Float) -> void
      def body_timeouts(time)
        rate = @config.min_body_rate > 0 && @config.body_rate_period > 0.0
        slow = nil
        @transports.each_value do |transport|
          next unless transport.awaiting_body?

          unless @config.body_timeout > 0.0 && time >= transport.started_at + @config.body_timeout
            next unless rate && time >= transport.rate_mark + @config.body_rate_period

            bytes = transport.received - transport.rate_bytes
            transport.rate_mark = time
            transport.rate_bytes = transport.received
            next if (transport.dispatched && !transport.chunks_empty?) || bytes >= @config.min_body_rate * @config.body_rate_period
          end

          slow ||= []
          slow << transport
        end
        return if slow.nil?

        slow.each do |transport|
          @counters.count("timeout.body")
          if transport.dispatched
            transport.reset_code = HTTP2::Frame::CANCEL
            @engine.reset(transport.stream_id, HTTP2::Frame::CANCEL)
            transport.broadcast
          else
            @engine.send_head(transport.stream_id, 408, dated, true)
            @engine.reset(transport.stream_id, HTTP2::Frame::NO_ERROR)
            release_preconsumed(transport)
            @transports.delete(transport.stream_id)
            @closing = true if @engine.record_refusal(time)
            @last_active = time
          end
        end
      end
    end
  end
end
