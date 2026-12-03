require "tana/server/output_budget"

module Tana
  class Server
    # Complete HTTP/2 responses that the client has not taken yet. The
    # session sends them as output room and send window appear, after the
    # app returned. The threaded session holds its mutex for each call.
    # An includer has now, retire, output_deferred and stream_ended.
    module DeferredResponses
      # What a waiting response holds in addition to its body.
      DEFER_OVERHEAD = 4096
      EMPTY_FIELDS = Fields.new(HTTP2::HPACK::Block.new)

      private

      #: (Transport, String) -> void
      def send_builtin_body(transport, body)
        sent = @engine.send_data(transport.stream_id, body, 0, body.bytesize, true)
        return if sent < 0 || sent == body.bytesize

        transport.app_done = true
        @engine.reset(transport.stream_id, HTTP2::Frame::CANCEL) unless defer(transport, body, sent, 0, EMPTY_FIELDS)
        nil
      end

      # Takes the rest of a response from the app. False when the response
      # budget is full.
      #: (Transport, String, Integer, Integer, Fields) -> bool
      def defer(transport, bytes, offset, status, fields)
        if transport.tunnel
          transport.undeferrable = true
          return false
        end

        size = bytes.bytesize - offset
        key = client_key(transport)
        unless @response_budget.reserve(key, size + DEFER_OVERHEAD)
          transport.undeferrable = true
          return false
        end

        transport.deferred_body = WriteBudget.tail(bytes, offset)
        transport.deferred_offset = 0
        transport.deferred_status = status
        transport.deferred_fields = fields
        transport.stalled_at = now
        @deferred[transport.stream_id] = transport
        @counters.count("response.deferred", @id)
        pump(transport)
        output_deferred
        true
      end

      #: () -> void
      def pump_deferred
        @deferred.keys.each do |id|
          transport = @deferred[id]
          pump(transport) if transport
        end
      end

      # Gives the engine what the output budgets and send windows allow.
      #: (Transport) -> void
      def pump(transport)
        body = transport.deferred_body
        return if body.nil?

        length = body.bytesize
        while transport.reset_code < 0 && !output_full?(transport)
          if transport.deferred_status > 0
            before = @engine.output_size
            return undeferred(transport) unless @engine.send_head(transport.stream_id, transport.deferred_status, transport.deferred_fields, false)

            transport.response_status = transport.deferred_status
            transport.deferred_status = 0
            transport.output_bytes += @engine.output_size - before
            @want_write = true
            next
          end
          left = length - transport.deferred_offset
          budget = data_budget(transport)
          take = left < budget ? left : budget
          before = @engine.output_size
          accepted = @engine.send_data(transport.stream_id, body, transport.deferred_offset, take, take == left)
          return undeferred(transport) if accepted < 0
          # An empty body still ends the stream.
          break if accepted == 0 && left > 0

          @want_write = true
          transport.output_bytes += @engine.output_size - before
          transport.response_bytes += accepted
          transport.deferred_offset += accepted
          if transport.stalled_at >= 0.0
            transport.write_wait += now - transport.stalled_at
            transport.stalled_at = -1.0
          end
          credit_write(transport, accepted)
          return undeferred(transport) if transport.deferred_offset == length
        end
        return if transport.deferred_body.nil?
        return undeferred(transport) if transport.reset_code >= 0

        transport.stalled_at = now if transport.stalled_at < 0.0
        nil
      end

      # Seconds to the first time limit of a deferred response, or -1.0.
      #: () -> Float
      def deferred_left
        left = -1.0
        time = now
        @deferred.each_value do |transport|
          one = @config.write_timeout - transport.write_wait - (time - transport.stalled_at)
          one = 0.0 if one < 0.0
          left = one if left < 0.0 || one < left
        end
        left
      end

      # Ends the responses past their time limit, and those that the
      # response budget takes back for other clients.
      #: () -> bool
      def expire_deferred
        time = now
        ended = false
        @deferred.keys.each do |id|
          transport = @deferred[id]
          next if transport.nil?

          body = transport.deferred_body
          next if body.nil?

          if transport.write_wait + (time - transport.stalled_at) >= @config.write_timeout
            @counters.count("timeout.write", @id)
          elsif @response_budget.shed?(client_key(transport), body.bytesize + DEFER_OVERHEAD)
            @counters.count("limit.output", @id)
          else
            next
          end
          ended = true
          @engine.reset(Integer(transport.stream_id), HTTP2::Frame::CANCEL)
          transport.reset_code = HTTP2::Frame::CANCEL
          @want_write = true
          undeferred(transport)
        end
        ended
      end

      # The response was sent or given up.
      #: (Transport) -> void
      def undeferred(transport)
        body = transport.deferred_body
        return if body.nil?

        transport.deferred_body = nil
        @response_budget.release(client_key(transport), body.bytesize + DEFER_OVERHEAD)
        @deferred.delete(transport.stream_id)
        return unless transport.app_done

        retire(transport)
        stream_ended(transport)
        output_ended if @draining && @transports.empty? && !@dead
        nil
      end

      # The app returned and the response waits: only the response, the
      # client key and what the access log prints stay in memory.
      #: (Transport) -> void
      def drop_headers(transport)
        client_key(transport)
        request = transport.request
        transport.request = request.summary unless request.nil?
        transport.drop_fields(EMPTY_FIELDS)
        stream = @engine.stream(transport.stream_id)
        stream.drop_fields(EMPTY_FIELDS) if stream
        @pending_headers.release(transport.stream_id) if transport.ended
        release_preconsumed(transport)
      end

      # The client address, also with no response budget per address:
      # the output waits count by it.
      #: (Transport) -> String
      def client_key(transport)
        transport.client_key ||= @pending_headers.key(transport.stream_id, transport.fields)
      end
    end
  end
end
