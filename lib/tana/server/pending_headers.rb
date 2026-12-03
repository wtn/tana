require "tana/http2/rate_limit"
require "tana/server/body_budget"

module Tana
  class Server
    # The header storage of requests that wait for their body, and apart
    # from it the storage of requests that are complete or run the app.
    class HeaderBudget < BodyBudget
      attr_reader :running #: BodyBudget

      #: (Config) -> void
      def initialize(config)
        super(config, config.max_buffered_header_bytes, config.max_buffered_header_bytes_per_address)
        @running = BodyBudget.new(config, config.max_running_header_bytes, config.max_running_header_bytes_per_address)
      end

      #: () -> Integer
      def used
        super + @running.used
      end
    end

    # The header reservations of one connection. A reservation is made
    # before the engine queues the request and lasts until the stream ends,
    # or for a request that was dispatched until the app returns.
    class PendingHeaders
      STREAM_OVERHEAD = 1024
      FIELD_OVERHEAD = 64

      class Reservation
        attr_reader :key #: String
        attr_accessor :size #: Integer
        attr_accessor :running #: bool
        attr_accessor :held #: bool

        #: (String, bool) -> void
        def initialize(key, running)
          @key = key
          @running = running
          @size = 0
          @held = false
        end
      end

      # @rbs @reservations: Hash[Integer, Reservation]
      # @rbs @uploads: Hash[String, Integer]

      def initialize(config, budget, peer, tls_verified, proxy_protocol = false)
        @budget = budget
        @running = budget.is_a?(HeaderBudget) ? budget.running : budget
        @peer = peer
        @tls_verified = tls_verified
        @proxy_protocol = proxy_protocol
        proxy = config.proxy
        @shared = proxy ? proxy.trusted_peer?(peer, tls_verified, proxy_protocol) : false
        # With no proxy, one client for the whole connection.
        @client = proxy ? nil : budget.address_key(peer)
        @limit = config.connection_header_budget
        # The bytes of incomplete requests on this connection by client.
        @uploads = {}
        @closed = false
        @reservations = {}
        @refused = HTTP2::RateLimit.new([@limit, config.max_header_list_size].max, 10.0)
      end

      # True for the connection of a trusted proxy, with many users.
      #: () -> bool
      def shared?
        @shared
      end

      # complete is true for a request that waits for no body.
      #: (Integer, Fields, ?bool) -> bool
      def reserve(id, fields, complete = false)
        return false if @closed

        entry = Reservation.new(address(fields), complete)
        return false unless charge(entry, STREAM_OVERHEAD + storage(fields))

        @reservations[id] = entry
        true
      end

      # Adds the trailers to the reservation of their request.
      #: (Integer, Fields) -> bool
      def trailers(id, fields)
        entry = @reservations[id]
        return false if entry.nil?

        charge(entry, storage(fields))
      end

      # The budget key of the client that sent the request.
      #: (Integer, Fields) -> String
      def key(id, fields)
        entry = @reservations[id]
        entry.nil? ? address(fields) : entry.key
      end

      #: (Float, Integer) -> bool
      def refused_limit?(now, size)
        !@shared && @refused.hit(now, size)
      end

      # Keeps the reservation past the end of the stream and of the
      # connection, until release: the app runs with the fields.
      #: (Integer) -> void
      def hold(id)
        entry = @reservations[id]
        return if entry.nil?

        entry.held = true
        return if entry.running || !@running.reserve(entry.key, entry.size)

        discharge(entry)
        entry.running = true
        nil
      end

      # The stream ended.
      #: (Integer) -> void
      def forget(id)
        entry = @reservations[id]
        release(id) unless entry.nil? || entry.held
      end

      #: (Integer) -> void
      def release(id)
        entry = @reservations.delete(id)
        discharge(entry) if entry
      end

      # The connection ended.
      #: () -> void
      def clear
        @closed = true
        @reservations.keys.each { |id| forget(Integer(id)) }
      end

      private

      #: (Fields) -> String
      def address(fields)
        @client || @budget.address(@peer, fields, @tls_verified, @proxy_protocol)
      end

      # Twice the bytes for spare string capacity, and the field index.
      #: (Fields) -> Integer
      def storage(fields)
        block = fields.block
        (block.bytes.bytesize * 2) + (block.count * FIELD_OVERHEAD)
      end

      #: (Reservation, Integer) -> bool
      def charge(entry, size)
        key = entry.key
        if entry.running
          return false unless @running.reserve(key, size)
        else
          used = @uploads.fetch(key, 0)
          return false if size > @limit - used || !@budget.reserve(key, size)

          @uploads[key] = used + size
        end
        entry.size += size
        true
      end

      #: (Reservation) -> void
      def discharge(entry)
        key = entry.key
        if entry.running
          @running.release(key, entry.size)
          return
        end

        remaining = @uploads.fetch(key) - entry.size
        remaining == 0 ? @uploads.delete(key) : @uploads[key] = remaining
        @budget.release(key, entry.size)
      end
    end
  end
end
