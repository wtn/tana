require "tana/error"
require "tana/http2/field_name"
require "tana/http2/hpack/block"

module Tana
  # The fields of a request or a response, in wire order, over a
  # Tana::HTTP2::HPACK::Block. Names are stored in lowercase, and a name
  # given in another case is converted (RFC 9110 5.1, RFC 9113 8.2.1). A
  # value is a new BINARY String at each read.
  class Fields
    LIST = 0
    SINGLETON = 1
    JOINED = 2
    PSEUDO = 3
    # A field that repeats and is not joined: set-cookie (RFC 9110 5.3).
    SEPARATE = 4
    BULK_SCAN = RUBY_ENGINE == "ruby"
    VALUE_CONTROLS = "\x00-\x08\x0a-\x1f\x7f".freeze

    #: () -> Array[Integer]
    def self.build_policies
      policies = Array.new(HTTP2::FieldName::NAMES.length, LIST)
      policies[HTTP2::FieldName::AUTHORITY] = PSEUDO
      policies[HTTP2::FieldName::METHOD] = PSEUDO
      policies[HTTP2::FieldName::PATH] = PSEUDO
      policies[HTTP2::FieldName::SCHEME] = PSEUDO
      policies[HTTP2::FieldName::STATUS] = PSEUDO
      policies[HTTP2::FieldName::PROTOCOL] = PSEUDO
      policies[HTTP2::FieldName::CONTENT_LENGTH] = SINGLETON
      policies[HTTP2::FieldName::CONTENT_TYPE] = SINGLETON
      policies[HTTP2::FieldName::HOST] = SINGLETON
      policies[HTTP2::FieldName::COOKIE] = JOINED
      policies[HTTP2::FieldName::SET_COOKIE] = SEPARATE
      policies
    end

    # The policy of each field name id. A name with id 0 is a LIST.
    POLICIES = build_policies.freeze

    # Bitmask entry per field name id for SINGLETON and PSEUDO fields so
    # check runs in O(n) with zero allocations.
    #: () -> Array[Integer]
    def self.build_check_bits
      bits = Array.new(HTTP2::FieldName::NAMES.length, 0)
      shift = 0
      id = 0
      while id < POLICIES.length
        policy = POLICIES[id]
        if policy == SINGLETON || policy == PSEUDO
          bits[id] = 1 << shift
          shift += 1
        end
        id += 1
      end
      bits
    end

    CHECK_BITS = build_check_bits.freeze

    # Connection-specific fields are forbidden in responses (RFC 9113 8.2.2).
    CONNECTION_FIELDS = ["connection".freeze, "keep-alive".freeze, "proxy-connection".freeze, "transfer-encoding".freeze, "upgrade".freeze].freeze
    FORBIDDEN = -1
    RESPONSE_BITS = begin
      bits = CHECK_BITS.dup
      CONNECTION_FIELDS.each { |name| bits[HTTP2::FieldName.id(name)] = FORBIDDEN }
      bits.freeze
    end

    #: (Integer) -> bool
    def self.connection_specific?(id)
      RESPONSE_BITS[id] == FORBIDDEN
    end

    LIST_SEPARATOR = ", ".freeze
    # ! # $ % & ' * + - . ^ _ ` | ~
    TOKEN_PUNCTUATION = [0x21, 0x23, 0x24, 0x25, 0x26, 0x27, 0x2a, 0x2b, 0x2d, 0x2e, 0x5e, 0x5f, 0x60, 0x7c, 0x7e].freeze
    COOKIE_SEPARATOR = "; ".freeze

    attr_reader :block #: HTTP2::HPACK::Block

    #: (Integer) -> Integer
    def self.policy(id)
      POLICIES[id]
    end

    # The name with A to Z converted to a to z. A name with no byte in A
    # to Z is returned as is.
    #: (String) -> String
    def self.lowercase(name)
      length = name.bytesize
      if BULK_SCAN && length >= 8 && name.ascii_only?
        return name if name.count("A-Z".freeze) == 0
      end
      i = 0
      i += 1 while i < length && !upper?(name.getbyte(i))
      return name if i == length

      lower = name.dup
      while i < length
        byte = lower.getbyte(i)
        lower.setbyte(i, byte + 0x20) if upper?(byte)
        i += 1
      end
      lower
    end

    #: (Integer) -> bool
    def self.upper?(byte)
      byte >= 0x41 && byte <= 0x5a
    end

    #: (HTTP2::HPACK::Block) -> void
    def initialize(block)
      @block = block
    end

    #: () -> Integer
    def count
      @block.count
    end

    #: (Integer) -> String
    def name(index)
      @block.name(index)
    end

    #: (Integer) -> String
    def value(index)
      @block.value(index)
    end

    # The separator of the joined values of a name id, or nil for a field
    # that has the value of its first occurrence.
    #: (Integer) -> String?
    def self.separator(id)
      policy = POLICIES[id]
      return nil if policy == SINGLETON || policy == PSEUDO || policy == SEPARATE

      policy == JOINED ? COOKIE_SEPARATOR : LIST_SEPARATOR
    end

    # The value of the field, or nil. The values of a repeated field are
    # joined with ", ", and with "; " for cookie (RFC 9113 8.2.3). A
    # SINGLETON, PSEUDO or SEPARATE field has the value of its first
    # occurrence.
    #: (String) -> String?
    def [](name)
      name = Fields.lowercase(name)
      id = HTTP2::FieldName.id(name)
      return get(id) if id > 0

      first = find(name, 0)
      return nil if first < 0

      result = @block.value(first)
      i = find(name, first + 1)
      while i >= 0
        result << LIST_SEPARATOR << @block.value(i)
        i = find(name, i + 1)
      end
      result
    end

    # Same as [] for a name id of Tana::HTTP2::FieldName.
    #: (Integer) -> String?
    def get(id)
      first = find_id(id, 0)
      return nil if first < 0

      result = @block.value(first)
      separator = Fields.separator(id)
      return result if separator.nil?

      i = find_id(id, first + 1)
      while i >= 0
        result << separator << @block.value(i)
        i = find_id(id, i + 1)
      end
      result
    end

    # The value of each occurrence of the field, in wire order.
    #: (String) -> Array[String]
    def values(name)
      name = Fields.lowercase(name)
      id = HTTP2::FieldName.id(name)
      found = []
      i = id > 0 ? find_id(id, 0) : find(name, 0)
      while i >= 0
        found << @block.value(i)
        i = id > 0 ? find_id(id, i + 1) : find(name, i + 1)
      end
      found
    end

    #: (String) -> bool
    def include?(name)
      name = Fields.lowercase(name)
      id = HTTP2::FieldName.id(name)
      (id > 0 ? find_id(id, 0) : find(name, 0)) >= 0
    end

    # True when the first occurrence of the field with name id equals value.
    #: (Integer, String) -> bool
    def value_equal?(id, value)
      first = find_id(id, 0)
      return false if first < 0

      @block.value_equal?(first, value)
    end

    #: () { (String, String) -> void } -> void
    def each
      i = 0
      while i < @block.count
        yield @block.name(i), @block.value(i)
        i += 1
      end
    end

    # Appends a field. The name is a token, and the value has no NUL, CR
    # or LF and no whitespace at its start or end.
    #: (String, String) -> void
    def add(name, value)
      id = HTTP2::FieldName.id(name)
      if id > HTTP2::FieldName::PROTOCOL
        check_value(name, value)
        return @block.add_known(id, value)
      end

      name = Fields.lowercase(name)
      check_name(name)
      check_value(name, value)
      @block.add_strings(name, value)
    end

    # Replaces the occurrences of the field with one field.
    #: (String, String) -> void
    def set(name, value)
      id = HTTP2::FieldName.id(name)
      if id > HTTP2::FieldName::PROTOCOL
        check_value(name, value)
        remove_fields(name, id)
        return @block.add_known(id, value)
      end

      name = Fields.lowercase(name)
      check_name(name)
      check_value(name, value)
      delete(name)
      @block.add_strings(name, value)
    end

    # Removes the occurrences of the field. Returns the count removed.
    #: (String) -> Integer
    def delete(name)
      id = HTTP2::FieldName.id(name)
      if id == 0
        name = Fields.lowercase(name)
        id = HTTP2::FieldName.id(name)
      end
      remove_fields(name, id)
    end

    #: () -> void
    def clear
      @block.clear
    end

    # Raises for a second occurrence of a SINGLETON or PSEUDO field.
    #: () -> void
    def check
      check_bits(CHECK_BITS)
    end

    #: () -> void
    def check_response
      check_bits(RESPONSE_BITS)
    end

    def check_response_trailers
      check_response
      count.times do |i|
        field = name(i)
        case field
        when "content-length", "host", "set-cookie", "trailer", "content-type", "content-encoding",
             "content-range", "www-authenticate", "proxy-authenticate", "cache-control", "vary", "location"
          raise Error.new("RESPONSE-TRAILER-FIELD", "#{field} is forbidden in trailers")
        end
      end
    end

    private

    #: (Array[Integer]) -> void
    def check_bits(bits)
      seen = 0
      i = 0
      count = @block.count
      while i < count
        id = @block.name_id(i)
        bit = bits[id]
        if bit != 0
          if bit == FORBIDDEN
            raise Error.new("RESPONSE-CONNECTION-FIELD", "connection-specific field #{HTTP2::FieldName::NAMES[id]} in a response (RFC 9113 8.2.2)")
          end
          if (seen & bit) != 0
            if POLICIES[id] == PSEUDO
              raise Error.new("FIELDS-PSEUDO-REPEATED", "pseudo-header field #{HTTP2::FieldName::NAMES[id]} is repeated (RFC 9113 8.3)")
            end

            raise Error.new("FIELDS-SINGLETON-REPEATED", "field #{HTTP2::FieldName::NAMES[id]} is repeated")
          end
          seen |= bit
        end
        i += 1
      end
    end

    #: (String, Integer) -> Integer
    def remove_fields(name, id)
      removed = 0
      i = id > 0 ? find_id(id, 0) : find(name, 0)
      while i >= 0
        @block.remove(i)
        removed += 1
        i = id > 0 ? find_id(id, i) : find(name, i)
      end
      removed
    end

    #: (String) -> bool
    def self.lowercase_token?(name)
      length = name.bytesize
      i = 0
      while i < length
        byte = name.getbyte(i)
        return false unless (byte >= 0x61 && byte <= 0x7a) || (byte >= 0x30 && byte <= 0x39) || TOKEN_PUNCTUATION.include?(byte)

        i += 1
      end
      length > 0
    end

    # A token of RFC 9110 5.6.2, after Fields.lowercase.
    #: (String) -> void
    def check_name(name)
      return if HTTP2::FieldName.id(name) > HTTP2::FieldName::PROTOCOL

      return if Fields.lowercase_token?(name)

      raise Error.new("FIELDS-NAME", "field name #{name.inspect} is not a lowercase token (RFC 9113 8.2.1)")
    end

    #: (String, String) -> void
    def check_value(name, value)
      length = value.bytesize
      return if length == 0

      first = value.getbyte(0)
      last = value.getbyte(length - 1)
      if first == 0x20 || first == 0x09 || last == 0x20 || last == 0x09
        raise Error.new("FIELDS-VALUE", "value of #{name} starts or ends with whitespace (RFC 9113 8.2.1)")
      end
      if BULK_SCAN && length >= 16 && value.ascii_only?
        return if value.count(VALUE_CONTROLS) == 0
      end

      i = 0
      while i < length
        byte = value.getbyte(i)
        if (byte < 0x20 && byte != 0x09) || byte == 0x7f
          raise Error.new("FIELDS-VALUE", "value of #{name} contains byte 0x#{byte.to_s(16)} (RFC 9113 8.2.1)")
        end
        i += 1
      end
    end

    # The index of the first field with the name id from index on, or -1.
    #: (Integer, Integer) -> Integer
    def find_id(id, index)
      @block.find_id(id, index)
    end

    # The same for a name with id 0.
    #: (String, Integer) -> Integer
    def find(name, index)
      while index < @block.count
        return index if @block.name_id(index) == 0 && @block.name_equal?(index, name)

        index += 1
      end
      -1
    end

    #: (String) -> String
    def self.trim_ows(value)
      first = 0
      last = value.bytesize
      first += 1 while first < last && (value.getbyte(first) == 0x20 || value.getbyte(first) == 0x09)
      last -= 1 while last > first && (value.getbyte(last - 1) == 0x20 || value.getbyte(last - 1) == 0x09)
      first == 0 && last == value.bytesize ? value : value.byteslice(first, last - first)
    end
  end
end
