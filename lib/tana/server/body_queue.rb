require "tana/server/body_spool"

module Tana
  class Server
    module BodyQueue
      # Include an allowance for the String and the queue slot per chunk.
      CHUNK_OVERHEAD = 64

      # @rbs @chunks: Array[String]?
      # @rbs @spool: BodySpool?

      #: (String, String?, bool, ?bool) -> bool
      def push_chunk(chunk, peer, tls_verified, proxy_protocol = false)
        @body_key ||= @session.body_budget.client_key(peer, @fields, tls_verified, proxy_protocol)
        cost = chunk.bytesize + CHUNK_OVERHEAD
        return false unless @session.body_budget.reserve(@body_key, cost)

        @buffered_bytes += cost
        @chunks ||= []
        @chunks << chunk
        true
      end

      #: () -> String?
      def shift_chunk
        chunk = @chunks&.shift
        if chunk
          cost = chunk.bytesize + CHUNK_OVERHEAD
          @buffered_bytes -= cost
          @session.body_budget.release(@body_key, cost)
        end
        chunk
      end

      #: () -> bool
      def spooled?
        !@spool.nil?
      end

      #: (String, SpoolBudget, String?, bool, ?bool) -> bool
      def spill_to_spool(chunk, budget, peer, tls_verified, proxy_protocol = false)
        spool = @spool
        if spool.nil?
          spool = BodySpool.new(budget, budget.client_key(peer, @fields, tls_verified, proxy_protocol))
          begin
            while (existing = shift_chunk)
              unless spool.write(existing)
                spool.close
                return false
              end
            end
            unless spool.write(chunk)
              spool.close
              return false
            end
          rescue StandardError
            spool.close
            raise
          end
          @spool = spool
          return true
        end

        unless spool.write(chunk)
          close_spool
          return false
        end
        true
      end

      #: () -> void
      def rewind_spool
        spool = @spool
        spool.rewind unless spool.nil?
        nil
      end

      #: () -> String?
      def read_spool
        spool = @spool
        return nil if spool.nil?

        chunk = spool.read
        close_spool if chunk.nil?
        chunk
      end

      #: () -> void
      def close_spool
        spool = @spool
        return if spool.nil?

        @spool = nil
        spool.close
        nil
      end

      #: () -> void
      def check_body
        raise Error.new("STREAM-CANCELLED", "unread request body discarded") if @body_discarded
      end

      def discard_chunks
        @body_discarded = true unless chunks_empty?
        @chunks = nil
        @session.body_budget.release(@body_key, @buffered_bytes) if @buffered_bytes > 0
        @buffered_bytes = 0
        close_spool
      end

      def chunks_empty?
        (@chunks.nil? || @chunks.empty?) && @spool.nil?
      end
    end
  end
end
