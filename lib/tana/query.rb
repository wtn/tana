require "tana/error"
require "tana/percent"

module Tana
  # The name-value pairs of a query string or of an
  # application/x-www-form-urlencoded body, in order, as the parser of
  # WHATWG URL 5.1 reads them. The policy entries are in
  # docs/policy/query.md.
  class Query
    MAX_LENGTH = 16_384
    MAX_PAIRS = 512

    # The default of Tana::Server::Config#body_buffer_limit.
    FORM_MAX_LENGTH = 1_048_576
    FORM_MAX_PAIRS = 4096

    QUERY = "query".freeze
    FORM = "form body".freeze
    LENGTH = "QUERY-LENGTH".freeze
    PAIRS = "QUERY-PAIRS".freeze
    FORM_LENGTH = "QUERY-FORM-LENGTH".freeze
    FORM_PAIRS = "QUERY-FORM-PAIRS".freeze

    attr_reader :count #: Integer

    # The pairs of the part of :path after the first "?".
    #: (String) -> Query
    def self.parse(input)
      scan(input, QUERY, MAX_LENGTH, LENGTH, MAX_PAIRS, PAIRS)
    end

    # The pairs of an application/x-www-form-urlencoded body of at most
    # max_length bytes.
    #: (String, ?Integer) -> Query
    def self.parse_form(input, max_length = FORM_MAX_LENGTH)
      scan(input, FORM, max_length, FORM_LENGTH, FORM_MAX_PAIRS, FORM_PAIRS)
    end

    #: (String, String, Integer, String, Integer, String) -> Query
    def self.scan(input, what, max_length, length_rule, max_pairs, pairs_rule)
      stop = input.bytesize
      raise Error.new(length_rule, "#{what}: longer than #{max_length} bytes") if stop > max_length

      names = []
      values = []
      position = 0
      while position < stop
        start = position
        mark = -1
        while position < stop
          byte = input.getbyte(position)
          break if byte == 0x26

          mark = position if byte == 0x3d && mark < 0
          position += 1
        end
        if position > start
          raise Error.new(pairs_rule, "#{what}: more than #{max_pairs} pairs") if names.length == max_pairs

          if mark < 0
            name = Percent.decode(input, start, position - start, true)
            value = Percent.decode(input, position, 0, true)
          else
            name = Percent.decode(input, start, mark - start, true)
            value = Percent.decode(input, mark + 1, position - mark - 1, true)
          end
          unless name.valid_encoding? && value.valid_encoding?
            raise Error.new("QUERY-UTF8", "#{what}: the pair at byte #{start} is not UTF-8 after percent-decoding")
          end

          names << name
          values << value
        end
        position += 1
      end
      new(names, values)
    end

    #: (Array[String], Array[String]) -> void
    def initialize(names, values)
      @names = names
      @values = values
      @count = names.length
    end

    # The name of the pair at index, where 0 is the first pair.
    #: (Integer) -> String
    def name(index)
      raise IndexError, "query: no pair at index #{index}" if index < 0 || index >= @count

      @names[index]
    end

    #: (Integer) -> String
    def value(index)
      raise IndexError, "query: no pair at index #{index}" if index < 0 || index >= @count

      @values[index]
    end

    # The value of the first pair with the name, or nil.
    #: (String) -> String?
    def [](name)
      index = 0
      while index < @count
        return @values[index] if @names[index] == name

        index += 1
      end
      nil
    end

    # The values of the pairs with the name, in order.
    #: (String) -> Array[String]
    def values(name)
      out = []
      index = 0
      while index < @count
        out << @values[index] if @names[index] == name
        index += 1
      end
      out
    end
  end
end
