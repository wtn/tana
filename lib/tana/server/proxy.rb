require "tana/error"
require "tana/field_value/forwarded"
require "tana/field_value/x_forwarded_for"
require "tana/fields"
require "tana/request"
require "tana/server/networks"

module Tana
  class Server
    # The proxies a listener trusts, and the one field the proxies
    # append the client address to. The other field is not read.
    class Proxy
      FORWARDED = 1
      X_FORWARDED_FOR = 2

      FORWARDED_NAME = "forwarded".freeze
      X_FORWARDED_FOR_NAME = "x-forwarded-for".freeze
      X_FORWARDED_PROTO_NAME = "x-forwarded-proto".freeze
      X_FORWARDED_HOST_NAME = "x-forwarded-host".freeze
      HTTP = "http".freeze
      HTTPS = "https".freeze

      # field is FORWARDED or X_FORWARDED_FOR. addresses are the IP
      # addresses and the prefixes (10.0.0.0/8, 2001:db8::/32) of the
      # trusted proxies; an entry that is neither raises Tana::Error
      # with the rule PROXY-ADDRESS. unix is true when a peer on a UNIX
      # socket listener is a trusted proxy. tls is true when a peer
      # authenticated by mTLS client certificate is a trusted proxy.
      #: (Integer, Array[String], ?unix: bool, ?tls: bool) -> void
      def initialize(field, addresses, unix: false, tls: false)
        @field = field
        @networks = Networks.new(addresses)
        @unix = unix
        @tls = tls
      end

      #: () -> bool
      def tls?
        @tls
      end

      #: (String) -> bool
      def trusted?(address)
        @networks.include?(address)
      end

      #: (String?, ?bool) -> bool
      def trusted_peer?(peer_address, tls_verified = false)
        (tls_verified && @tls) || (peer_address.nil? ? @unix : @networks.include?(peer_address))
      end

      # The address of the client. For a trusted peer, the rightmost
      # address in the field that is not a trusted proxy, or nil when
      # that element has no address. Raises Tana::Error for a malformed
      # field from a trusted peer.
      #: (String?, Fields, ?bool) -> String?
      def client_address(peer_address, fields, tls_verified = false)
        return peer_address unless trusted_peer?(peer_address, tls_verified)

        @field == FORWARDED ? from_forwarded(peer_address, fields) : from_x_forwarded_for(peer_address, fields)
      end

      # The outer scheme ("http" or "https") reported by a trusted proxy,
      # or fallback when the peer is untrusted or no scheme header is present.
      #: (String?, Fields, String, ?bool) -> String
      def forwarded_scheme(peer_address, fields, fallback, tls_verified = false)
        return fallback unless trusted_peer?(peer_address, tls_verified)

        if @field == FORWARDED
          value = fields[FORWARDED_NAME]
          return fallback if value.nil?

          parser = FieldValue::Forwarded.new
          index = forwarded_edge_index(parser, value)
          return fallback if index < 0

          proto = parser.proto(index)
          proto.nil? ? fallback : proto
        else
          parse_x_forwarded_proto(fields[X_FORWARDED_PROTO_NAME], fallback)
        end
      end

      # The outer host reported by a trusted proxy, or nil when the peer
      # is untrusted or no host header is present.
      #: (String?, Fields, ?bool) -> String?
      def forwarded_host(peer_address, fields, tls_verified = false)
        return nil unless trusted_peer?(peer_address, tls_verified)

        if @field == FORWARDED
          value = fields[FORWARDED_NAME]
          return nil if value.nil?

          parser = FieldValue::Forwarded.new
          index = forwarded_edge_index(parser, value)
          index < 0 ? nil : parser.host(index)
        else
          parse_x_forwarded_host(fields[X_FORWARDED_HOST_NAME])
        end
      end

      # Applies trusted client address, scheme, and host to request in one
      # pass over the proxy headers.
      #: (Request, String?, Fields, String, ?bool) -> void
      def apply(request, peer_address, fields, fallback_scheme, tls_verified = false)
        unless trusted_peer?(peer_address, tls_verified)
          request.remote_address = peer_address
          request.hop_scheme = fallback_scheme
          return
        end

        if @field == FORWARDED
          value = fields[FORWARDED_NAME]
          if value.nil?
            request.remote_address = peer_address
            request.hop_scheme = fallback_scheme
            return
          end
          parser = FieldValue::Forwarded.new
          index = forwarded_edge_index(parser, value)
          if index < 0
            request.remote_address = peer_address
            request.hop_scheme = fallback_scheme
          else
            request.remote_address = parser.for_address(index)
            proto = parser.proto(index)
            request.hop_scheme = proto.nil? ? fallback_scheme : proto
            request.forwarded_host = parser.host(index)
          end
        else
          request.remote_address = from_x_forwarded_for(peer_address, fields)
          request.hop_scheme = parse_x_forwarded_proto(fields[X_FORWARDED_PROTO_NAME], fallback_scheme)
          request.forwarded_host = parse_x_forwarded_host(fields[X_FORWARDED_HOST_NAME])
        end
      end

      private

      #: (FieldValue::Forwarded, String) -> Integer
      def forwarded_edge_index(parser, value)
        i = parser.parse(value) - 1
        return -1 if i < 0

        last = i
        while i >= 0
          address = parser.for_address(i)
          return i if address.nil? || !@networks.include?(address)

          last = i
          i -= 1
        end
        last
      end

      #: (String?, String) -> String
      def parse_x_forwarded_proto(value, fallback)
        return fallback if value.nil?

        token = last_list_token(value)
        return fallback if token.nil?

        lower = token.downcase
        return HTTP if lower == HTTP
        return HTTPS if lower == HTTPS

        raise Error.new("FORWARDED-PROTO", "X-Forwarded-Proto value is not http or https")
      end

      #: (String?) -> String?
      def parse_x_forwarded_host(value)
        return nil if value.nil?

        token = last_list_token(value)
        return nil if token.nil?

        i = 0
        stop = token.bytesize
        while i < stop
          byte = token.getbyte(i)
          if byte <= 0x20 || byte >= 0x7f || byte == 0x2f || byte == 0x5c || byte == 0x40
            raise Error.new("FORWARDED-HOST", "X-Forwarded-Host contains an invalid byte")
          end
          i += 1
        end
        token
      end

      #: (String) -> String?
      def last_list_token(value)
        stop = value.bytesize
        comma = value.rindex(",")
        start = comma.nil? ? 0 : comma + 1
        while start < stop
          b = value.getbyte(start)
          break unless b == 0x20 || b == 0x09

          start += 1
        end
        while stop > start
          b = value.getbyte(stop - 1)
          break unless b == 0x20 || b == 0x09

          stop -= 1
        end
        return nil if start >= stop

        value.byteslice(start, stop - start)
      end

      #: (String?, Fields) -> String?
      def from_forwarded(peer_address, fields)
        value = fields[FORWARDED_NAME]
        return peer_address if value.nil?

        parser = FieldValue::Forwarded.new
        i = parser.parse(value) - 1
        address = peer_address
        while i >= 0
          address = parser.for_address(i)
          return address if address.nil? || !@networks.include?(address)

          i -= 1
        end
        address
      end

      #: (String?, Fields) -> String?
      def from_x_forwarded_for(peer_address, fields)
        value = fields[X_FORWARDED_FOR_NAME]
        return peer_address if value.nil?

        parser = FieldValue::XForwardedFor.new
        i = parser.parse(value) - 1
        address = peer_address
        while i >= 0
          address = parser.address(i)
          return address unless @networks.include?(address)

          i -= 1
        end
        address
      end
    end
  end
end
