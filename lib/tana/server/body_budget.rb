require "tana/server/networks"

module Tana
  class Server
    # A reservation counts against both the server and the client address.
    class BodyBudget
      # @rbs @addresses: Hash[String, Integer]

      #: (Config, ?Integer, ?Integer) -> void
      def initialize(config, limit = config.max_buffered_body_bytes, per_address = config.max_buffered_body_bytes_per_address)
        @config = config
        @limit = limit
        @per_address = per_address
        @used = 0
        @addresses = {}
        @mutex = Mutex.new
      end

      #: () -> Integer
      def used
        @mutex.synchronize { @used }
      end

      #: (String?, Fields, bool, ?bool) -> String
      def client_key(peer, fields, tls_verified, proxy_protocol = false)
        return "" if @per_address <= 0

        address(peer, fields, tls_verified, proxy_protocol)
      end

      # The key of the client address, also with no limit per address.
      #: (String?, Fields, bool, ?bool) -> String
      def address(peer, fields, tls_verified, proxy_protocol = false)
        proxy = @config.proxy
        address = proxy ? proxy.client_address(peer, fields, tls_verified, proxy_protocol) : peer
        address_key(address || peer)
      rescue Error
        # Dispatch handles malformed proxy fields with a 400.
        address_key(peer)
      end

      #: (String, Integer) -> bool
      def reserve(key, bytes)
        return true if bytes <= 0

        @mutex.synchronize do
          return false if bytes > @limit - @used

          if @per_address > 0
            current = @addresses.fetch(key, 0)
            return false if bytes > @per_address - current

            @addresses[key] = current + bytes
          end
          @used += bytes
          true
        end
      end

      #: (String, Integer) -> void
      def release(key, bytes)
        return if bytes <= 0

        @mutex.synchronize do
          if @per_address > 0
            remaining = @addresses.fetch(key) - bytes
            if remaining == 0
              @addresses.delete(key)
            else
              @addresses[key] = remaining
            end
          end
          @used -= bytes
        end
        nil
      end

      #: (String?) -> String
      def address_key(address)
        BodyBudget.address_key(address)
      end

      #: (String?) -> String
      def self.address_key(address)
        return "" if address.nil?

        ip = Networks::Address.new
        return address unless ip.parse(address, 0, address.bytesize)

        ip.size == 4 ? ip.a.to_s : "#{ip.a}:#{ip.b}"
      end
    end
  end
end
