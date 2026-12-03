require "tana/error"
require "tana/field_value/forwarded"
require "tana/field_value/x_forwarded_for"
require "tana/fields"
require "tana/http2/request_fields"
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
      #: (Integer, Array[String], ?unix: bool, ?tls: bool, ?scheme: bool, ?host: bool) -> void
      def initialize(field, addresses, unix: false, tls: false, scheme: false, host: false)
        @field = field
        @networks = Networks.new(addresses)
        @unix = unix
        @tls = tls
        @scheme = scheme
        @host = host
      end

      #: () -> bool
      def tls?
        @tls
      end

      #: (String) -> bool
      def trusted?(address)
        @networks.include?(address)
      end

      # A PROXY v2 listener supplies the client address and disables a
      # second address lookup through HTTP forwarding fields.
      #: (String?, ?bool, ?bool) -> bool
      def trusted_peer?(peer_address, tls_verified = false, proxy_protocol = false)
        return false if proxy_protocol

        (tls_verified && @tls) || (peer_address.nil? ? @unix : @networks.include?(peer_address))
      end

      # The address of the client. For a trusted peer, the rightmost
      # address in the field that is not a trusted proxy, or nil when
      # that element has no address. Raises Tana::Error for a malformed
      # field from a trusted peer.
      #: (String?, Fields, ?bool, ?bool) -> String?
      def client_address(peer_address, fields, tls_verified = false, proxy_protocol = false)
        return peer_address unless trusted_peer?(peer_address, tls_verified, proxy_protocol)

        @field == FORWARDED ? from_forwarded(peer_address, fields) : x_edge(peer_address, fields).address
      end

      # The outer scheme ("http" or "https") reported by a trusted proxy,
      # or fallback when the peer is untrusted or no scheme header is present.
      #: (String?, Fields, String, ?bool, ?bool) -> String
      def forwarded_scheme(peer_address, fields, fallback, tls_verified = false, proxy_protocol = false)
        return fallback unless @scheme && trusted_peer?(peer_address, tls_verified, proxy_protocol)

        if @field == FORWARDED
          value = fields[FORWARDED_NAME]
          return fallback if value.nil?

          parser = FieldValue::Forwarded.new
          index = forwarded_edge_index(parser, value)
          return fallback if index < 0

          proto = parser.proto(index)
          proto.nil? ? fallback : proto
        else
          parse_x_forwarded_proto(fields[X_FORWARDED_PROTO_NAME], fallback, x_edge(peer_address, fields).depth)
        end
      end

      # The outer host reported by a trusted proxy, or nil when the peer
      # is untrusted or no host header is present.
      #: (String?, Fields, ?bool, ?bool) -> String?
      def forwarded_host(peer_address, fields, tls_verified = false, proxy_protocol = false)
        return nil unless @host && trusted_peer?(peer_address, tls_verified, proxy_protocol)

        if @field == FORWARDED
          value = fields[FORWARDED_NAME]
          return nil if value.nil?

          parser = FieldValue::Forwarded.new
          index = forwarded_edge_index(parser, value)
          index < 0 ? nil : checked_host(parser.host(index))
        else
          parse_x_forwarded_host(fields[X_FORWARDED_HOST_NAME], x_edge(peer_address, fields).depth)
        end
      end

      # Applies trusted client address, scheme, and host to request in one
      # pass over the proxy headers.
      #: (Request, String?, Fields, String, ?bool, ?bool) -> void
      def apply(request, peer_address, fields, fallback_scheme, tls_verified = false, proxy_protocol = false)
        unless trusted_peer?(peer_address, tls_verified, proxy_protocol)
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
            proto = @scheme ? parser.proto(index) : nil
            request.hop_scheme = proto.nil? ? fallback_scheme : proto
            request.forwarded_host = checked_host(parser.host(index)) if @host
          end
        else
          edge = x_edge(peer_address, fields)
          request.remote_address = edge.address
          depth = edge.depth
          request.hop_scheme = @scheme ? parse_x_forwarded_proto(fields[X_FORWARDED_PROTO_NAME], fallback_scheme, depth) : fallback_scheme
          request.forwarded_host = parse_x_forwarded_host(fields[X_FORWARDED_HOST_NAME], depth) if @host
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

      #: (String?, String, Integer) -> String
      def parse_x_forwarded_proto(value, fallback, depth)
        return fallback if value.nil?

        token = edge_token(value, depth)

        lower = token.downcase
        return HTTP if lower == HTTP
        return HTTPS if lower == HTTPS

        raise Error.new("FORWARDED-PROTO", "X-Forwarded-Proto value is not http or https")
      end

      #: (String?, Integer) -> String?
      def parse_x_forwarded_host(value, depth)
        return nil if value.nil?

        checked_host(edge_token(value, depth))
      end

      def checked_host(token)
        return nil if token.nil?

        HTTP2::RequestFields.check_authority_bytes(token, 0, token.bytesize)
        token
      rescue Error
        raise Error.new("FORWARDED-HOST", "invalid forwarded authority")
      end

      #: (String, Integer) -> String
      def edge_token(value, depth)
        stop = value.bytesize
        depth.times do
          comma = value.byterindex(",", stop - 1)
          break unless comma

          stop = comma
          break if stop.zero?
        end
        comma = value.byterindex(",", stop - 1) if stop > 0
        start = comma ? comma + 1 : 0
        Fields.trim_ows(value.byteslice(start, stop - start))
      end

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

      class Edge
        attr_reader :address #: String?
        attr_reader :depth #: Integer

        #: (String?, Integer) -> void
        def initialize(address, depth)
          @address = address
          @depth = depth
        end
      end

      #: (String?, Fields) -> Edge
      def x_edge(peer_address, fields)
        value = fields[X_FORWARDED_FOR_NAME]
        return Edge.new(peer_address, 0) if value.nil?

        parser = FieldValue::XForwardedFor.new
        last = parser.parse(value) - 1
        i = last
        address = peer_address
        while i >= 0
          address = parser.address(i)
          return Edge.new(address, last - i) unless @networks.include?(address)

          i -= 1
        end
        Edge.new(address, last)
      end
    end
  end
end
