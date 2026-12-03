module Tana
  module HTTP2
    # Integer ids for known field names. Id 0 is a name outside the table.
    module FieldName
      NAMES = [
        "",
        ":authority",
        ":method",
        ":path",
        ":scheme",
        ":status",
        ":protocol",
        "accept",
        "accept-charset",
        "accept-encoding",
        "accept-language",
        "accept-ranges",
        "access-control-allow-credentials",
        "access-control-allow-headers",
        "access-control-allow-methods",
        "access-control-allow-origin",
        "access-control-expose-headers",
        "access-control-max-age",
        "access-control-request-headers",
        "access-control-request-method",
        "age",
        "allow",
        "authorization",
        "cache-control",
        "connection",
        "content-disposition",
        "content-encoding",
        "content-language",
        "content-length",
        "content-location",
        "content-range",
        "content-security-policy",
        "content-type",
        "cookie",
        "date",
        "dnt",
        "etag",
        "expect",
        "expires",
        "forwarded",
        "from",
        "host",
        "if-match",
        "if-modified-since",
        "if-none-match",
        "if-range",
        "if-unmodified-since",
        "keep-alive",
        "last-modified",
        "link",
        "location",
        "max-forwards",
        "origin",
        "pragma",
        "priority",
        "proxy-authenticate",
        "proxy-authorization",
        "proxy-connection",
        "range",
        "referer",
        "refresh",
        "retry-after",
        "sec-ch-ua",
        "sec-ch-ua-mobile",
        "sec-ch-ua-platform",
        "sec-fetch-dest",
        "sec-fetch-mode",
        "sec-fetch-site",
        "sec-fetch-user",
        "sec-websocket-accept",
        "sec-websocket-extensions",
        "sec-websocket-key",
        "sec-websocket-protocol",
        "sec-websocket-version",
        "server",
        "set-cookie",
        "strict-transport-security",
        "te",
        "traceparent",
        "tracestate",
        "trailer",
        "transfer-encoding",
        "upgrade",
        "upgrade-insecure-requests",
        "user-agent",
        "vary",
        "via",
        "www-authenticate",
        "x-content-type-options",
        "x-forwarded-for",
        "x-forwarded-host",
        "x-forwarded-proto",
        "x-frame-options",
        "x-request-id",
        "x-requested-with",
        "referrer-policy",
        "x-permitted-cross-domain-policies",
        "x-runtime",
        "x-xss-protection",
      ].each { |name| name.freeze }.freeze

      AUTHORITY = 1
      METHOD = 2
      PATH = 3
      SCHEME = 4
      STATUS = 5
      PROTOCOL = 6
      AUTHORIZATION = 22
      CONTENT_LENGTH = 28
      CONTENT_TYPE = 32
      COOKIE = 33
      EXPECT = 37
      HOST = 41
      SET_COOKIE = 75

      #: () -> Hash[String, Integer]
      def self.build_ids
        ids = {}
        id = 1
        while id < NAMES.length
          ids[NAMES[id]] = id
          id += 1
        end
        ids
      end

      IDS = build_ids.freeze

      # Fold the first and last ASCII letters to narrow the search.
      # match_ci? still checks the entire field.
      #: (String, Integer, Integer) -> Integer
      def self.wire_key(bytes, offset, length)
        first = bytes.getbyte(offset) | 0x20
        last = bytes.getbyte(offset + length - 1) | 0x20
        (length << 16) | (first << 8) | last
      end

      # Zero marks a shared key. Spinel keeps this flat table typed.
      #: () -> Hash[Integer, Integer]
      def self.build_wire_ids
        ids = {}
        id = 1
        while id < NAMES.length
          name = NAMES[id]
          key = wire_key(name, 0, name.bytesize)
          ids[key] = ids.key?(key) ? 0 : id
          id += 1
        end
        ids
      end

      WIRE_IDS = build_wire_ids.freeze

      #: () -> Integer
      def self.longest
        longest = 0
        NAMES.each { |name| longest = name.bytesize if name.bytesize > longest }
        longest
      end

      LONGEST = longest

      # The ids in order of name length.
      #: () -> Array[Integer]
      def self.build_by_length
        ids = []
        length = 1
        while length <= LONGEST
          id = 1
          while id < NAMES.length
            ids << id if NAMES[id].bytesize == length
            id += 1
          end
          length += 1
        end
        ids
      end

      BY_LENGTH = build_by_length.freeze

      # LENGTH_START[n] is the position in BY_LENGTH of the first name of
      # length n, and LENGTH_START[n + 1] is the position after the last.
      #: () -> Array[Integer]
      def self.build_length_start
        starts = Array.new(LONGEST + 2, 0)
        BY_LENGTH.each { |id| starts[NAMES[id].bytesize + 1] += 1 }
        length = 1
        while length < starts.length
          starts[length] += starts[length - 1]
          length += 1
        end
        starts
      end

      LENGTH_START = build_length_start.freeze

      #: (Integer) -> String
      def self.name_of(id)
        NAMES[id]
      end

      #: (String) -> Integer
      def self.id(name)
        IDS[name] || 0
      end

      # The id of the name at bytes[offset, length].
      #: (String, Integer, Integer) -> Integer
      def self.lookup(bytes, offset, length)
        return 0 if length > LONGEST

        i = LENGTH_START[length]
        stop = LENGTH_START[length + 1]
        while i < stop
          id = BY_LENGTH[i]
          return id if match?(NAMES[id], bytes, offset, length)

          i += 1
        end
        0
      end

      # The id of the name at bytes[offset, length], matching ASCII letters
      # without case.
      #: (String, Integer, Integer) -> Integer
      def self.lookup_ci(bytes, offset, length)
        return 0 if length <= 0 || length > LONGEST

        id = WIRE_IDS[wire_key(bytes, offset, length)]
        return 0 unless id
        return match_ci?(NAMES[id], bytes, offset, length) ? id : 0 if id > 0

        i = LENGTH_START[length]
        stop = LENGTH_START[length + 1]
        while i < stop
          id = BY_LENGTH[i]
          return id if match_ci?(NAMES[id], bytes, offset, length)

          i += 1
        end
        0
      end

      # Compares from the end, where names with a shared prefix differ.
      #: (String, String, Integer, Integer) -> bool
      def self.match?(name, bytes, offset, length)
        i = length - 1
        while i >= 0
          return false if name.getbyte(i) != bytes.getbyte(offset + i)

          i -= 1
        end
        true
      end

      #: (String, String, Integer, Integer) -> bool
      def self.match_ci?(name, bytes, offset, length)
        i = length - 1
        while i >= 0
          byte = bytes.getbyte(offset + i)
          byte += 0x20 if byte >= 0x41 && byte <= 0x5a
          return false if name.getbyte(i) != byte

          i -= 1
        end
        true
      end
    end
  end
end
