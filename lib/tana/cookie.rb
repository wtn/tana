module Tana
  # The pairs of a Cookie field value, or of several Cookie field
  # values joined with "; ". A pair that a user agent of rfc6265bis
  # does not send is skipped and counted, and parse does not raise.
  # The policy entries are in docs/policy/cookie.md.
  class Cookie
    MAX_PAIRS = 256
    MAX_PAIR_LENGTH = 4096
    # A pair that begins after this many bytes is not read.
    MAX_LENGTH = 32_768
    SPAN = 4
    # The bytes that a user agent does not store (rfc6265bis 5.7 step 3).
    CONTROLS = "\x00-\x08\x0a-\x1f\x7f".b.freeze

    attr_reader :count #: Integer

    # The number of pairs that parse skipped.
    attr_reader :skipped #: Integer

    #: (String) -> Cookie
    def self.parse(value)
      text = value.dup.force_encoding(Encoding::UTF_8)
      valid = text.valid_encoding?
      spans = []
      count = 0
      skipped = 0
      stop = value.bytesize
      position = 0
      raw = value.b
      clean = raw.count(CONTROLS) == 0
      mark = -1
      while position < stop
        if position >= MAX_LENGTH
          skipped += 1
          break
        end
        start = position
        position = raw.byteindex(";", start) || stop
        mark = raw.byteindex("=", start) || stop if mark < start
        equals = mark < position ? mark : -1
        control = !clean && control?(raw, start, position)
        last = position
        position += 1
        start += 1 while start < last && blank?(value.getbyte(start))
        last -= 1 while last > start && blank?(value.getbyte(last - 1))
        next if start == last

        if control || equals < 0 || !(valid || text.byteslice(start, last - start).valid_encoding?)
          skipped += 1
          next
        end
        name_stop = equals
        name_stop -= 1 while name_stop > start && blank?(value.getbyte(name_stop - 1))
        value_start = equals + 1
        value_start += 1 while value_start < last && blank?(value.getbyte(value_start))
        name_length = name_stop - start
        value_length = last - value_start
        if name_length == 0 || name_length + value_length > MAX_PAIR_LENGTH || count == MAX_PAIRS
          skipped += 1
          next
        end

        spans << start << name_length << value_start << value_length
        count += 1
      end
      new(text, spans, count, skipped)
    end

    #: (String, Integer, Integer) -> bool
    def self.control?(value, position, stop)
      while position < stop
        byte = value.getbyte(position)
        return true if (byte < 0x20 && byte != 0x09) || byte == 0x7f

        position += 1
      end
      false
    end

    #: (Integer) -> bool
    def self.blank?(byte)
      byte == 0x20 || byte == 0x09
    end

    #: (String, Array[Integer], Integer, Integer) -> void
    def initialize(value, spans, count, skipped)
      @value = value
      @spans = spans
      @count = count
      @skipped = skipped
    end

    # The name of the pair at index, where 0 is the first pair.
    #: (Integer) -> String
    def name(index)
      raise IndexError, "cookie: no pair at index #{index}" if index < 0 || index >= @count

      @value.byteslice(@spans[index * SPAN], @spans[(index * SPAN) + 1])
    end

    #: (Integer) -> String
    def value(index)
      raise IndexError, "cookie: no pair at index #{index}" if index < 0 || index >= @count

      @value.byteslice(@spans[(index * SPAN) + 2], @spans[(index * SPAN) + 3])
    end

    # The value of the first pair with the name, or nil.
    #: (String) -> String?
    def [](name)
      length = name.bytesize
      index = 0
      while index < @count
        base = index * SPAN
        if @spans[base + 1] == length && same?(name, @spans[base], length)
          return @value.byteslice(@spans[base + 2], @spans[base + 3])
        end

        index += 1
      end
      nil
    end

    private

    #: (String, Integer, Integer) -> bool
    def same?(name, offset, length)
      index = 0
      while index < length
        return false if name.getbyte(index) != @value.getbyte(offset + index)

        index += 1
      end
      true
    end
  end
end
