require "tana/http2/field_name"

module Tana
  module HTTP2
    module HPACK
      # The static table of RFC 7541 Appendix A. Index 1 is at position 0.
      STATIC_NAMES = [
        ":authority",
        ":method",
        ":method",
        ":path",
        ":path",
        ":scheme",
        ":scheme",
        ":status",
        ":status",
        ":status",
        ":status",
        ":status",
        ":status",
        ":status",
        "accept-charset",
        "accept-encoding",
        "accept-language",
        "accept-ranges",
        "accept",
        "access-control-allow-origin",
        "age",
        "allow",
        "authorization",
        "cache-control",
        "content-disposition",
        "content-encoding",
        "content-language",
        "content-length",
        "content-location",
        "content-range",
        "content-type",
        "cookie",
        "date",
        "etag",
        "expect",
        "expires",
        "from",
        "host",
        "if-match",
        "if-modified-since",
        "if-none-match",
        "if-range",
        "if-unmodified-since",
        "last-modified",
        "link",
        "location",
        "max-forwards",
        "proxy-authenticate",
        "proxy-authorization",
        "range",
        "referer",
        "refresh",
        "retry-after",
        "server",
        "set-cookie",
        "strict-transport-security",
        "transfer-encoding",
        "user-agent",
        "vary",
        "via",
        "www-authenticate",
      ].each { |name| name.freeze }.freeze

      STATIC_VALUES = [
        "",
        "GET",
        "POST",
        "/",
        "/index.html",
        "http",
        "https",
        "200",
        "204",
        "206",
        "304",
        "400",
        "404",
        "500",
        "",
        "gzip, deflate",
        "",
        "",
        "",
        "",
        "",
        "",
        "",
        "",
        "",
        "",
        "",
        "",
        "",
        "",
        "",
        "",
        "",
        "",
        "",
        "",
        "",
        "",
        "",
        "",
        "",
        "",
        "",
        "",
        "",
        "",
        "",
        "",
        "",
        "",
        "",
        "",
        "",
        "",
        "",
        "",
        "",
        "",
        "",
        "",
        "",
      ].each { |value| value.freeze }.freeze

      STATIC_LENGTH = 61

      STATIC_NAME_IDS = STATIC_NAMES.map { |name| FieldName.id(name) }.freeze

      #: () -> Array[Integer]
      def self.build_static_index
        indexes = Array.new(FieldName::NAMES.length, 0)
        i = STATIC_LENGTH - 1
        while i >= 0
          indexes[STATIC_NAME_IDS[i]] = i + 1
          i -= 1
        end
        indexes
      end

      # The lowest static index of each field name id, or 0.
      STATIC_INDEX = build_static_index.freeze
    end
  end
end
