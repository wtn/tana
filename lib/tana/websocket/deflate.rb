require "zlib"
require "tana/error"
require "tana/websocket/extension"

module Tana
  module WebSocket
    # permessage-deflate (RFC 7692), with no context takeover in either
    # direction: each message is compressed and decompressed on its
    # own. The policy entries are in docs/policy/websocket.md.
    class Deflate < Extension
      NAME = "permessage-deflate".freeze
      MAX_OFFER = 1024
      TAIL = "\x00\x00\xff\xff".b.freeze
      # A message shorter than this is sent as it is.
      MIN_LENGTH = 64
      # The bytes of compressed input between two checks of the size.
      SLICE = 256

      attr_reader :server_window_bits #: Integer

      # The extension for the first offer of permessage-deflate in the
      # value of sec-websocket-extensions that Tana supports, or nil.
      # Raises WEBSOCKET-EXTENSIONS for a value outside the grammar of
      # RFC 6455 9.1 or longer than MAX_OFFER.
      #: (String?) -> Deflate?
      def self.negotiate(value)
        return nil if value.nil?

        stop = value.bytesize
        raise Error.new("WEBSOCKET-EXTENSIONS", "websocket: sec-websocket-extensions is longer than #{MAX_OFFER} bytes") if stop > MAX_OFFER

        position = 0
        chosen = -1
        limited = false
        while true
          position = skip_ows(value, position, stop)
          start = position
          position = skip_token(value, position, stop)
          raise Error.new("WEBSOCKET-EXTENSIONS", "websocket: expected an extension name at byte #{position}") if position == start

          deflate = same?(NAME, value, start, position - start)
          usable = deflate
          bits = 15
          seen = 0
          position = skip_ows(value, position, stop)
          while position < stop && value.getbyte(position) == 0x3b
            position = skip_ows(value, position + 1, stop)
            name = position
            position = skip_token(value, position, stop)
            raise Error.new("WEBSOCKET-EXTENSIONS", "websocket: expected a parameter name at byte #{position}") if position == name

            name_length = position - name
            number = -1
            if position < stop && value.getbyte(position) == 0x3d
              position += 1
              after = skip_value(value, position, stop)
              quoted = value.getbyte(position) == 0x22
              digits = quoted ? position + 1 : position
              last = quoted ? after - 1 : after
              number = -2
              if last > digits && last - digits <= 3 && value.getbyte(digits) != 0x30
                number = 0
                while digits < last
                  byte = value.getbyte(digits)
                  if byte < 0x30 || byte > 0x39
                    number = -2
                    break
                  end
                  number = number * 10 + byte - 0x30
                  digits += 1
                end
              end
              position = after
            end
            if deflate
              id = parameter(value, name, name_length)
              if id < 0 || seen & (1 << id) != 0
                usable = false
              else
                seen |= 1 << id
                if id == SERVER_BITS
                  # zlib has no raw window of 256 bytes.
                  usable = false if number < 9 || number > 15
                  bits = number
                elsif id == CLIENT_BITS
                  usable = false if number != -1 && (number < 8 || number > 15)
                elsif number != -1
                  usable = false
                end
              end
            end
            position = skip_ows(value, position, stop)
          end
          if usable && chosen < 0
            chosen = bits
            limited = seen & (1 << SERVER_BITS) != 0
          end
          break if position == stop
          if value.getbyte(position) != 0x2c
            raise Error.new("WEBSOCKET-EXTENSIONS", "websocket: expected \",\" or \";\" at byte #{position}")
          end

          position += 1
        end
        chosen < 0 ? nil : new(chosen, limited)
      end

      #: (Integer, bool) -> void
      def initialize(server_window_bits, limit_window)
        @server_window_bits = server_window_bits
        @limit_window = limit_window
        @deflater = Zlib::Deflate.new(Zlib::DEFAULT_COMPRESSION, -server_window_bits)
        @inflater = Zlib::Inflate.new(-15)
      end

      #: () -> String
      def response_value
        value = "#{NAME}; server_no_context_takeover; client_no_context_takeover"
        value = "#{value}; server_max_window_bits=#{@server_window_bits}" if @limit_window
        value
      end

      # RFC 7692 7.2.2: appends 0x00 0x00 0xff 0xff and inflates. The
      # payload goes to zlib in slices, and the size of the result is
      # checked after each slice. The one inflater reads the messages
      # of the connection as one stream, which is right with and
      # without context takeover by the client.
      #: (String, Integer) -> String
      def inflate(payload, max)
        out = String.new(encoding: Encoding::BINARY)
        begin
          before = @inflater.total_in
          position = 0
          while position < payload.bytesize
            @inflater.inflate(payload.byteslice(position, SLICE)) do |part|
              if out.bytesize + part.bytesize > max
                raise Error.new("WEBSOCKET-MESSAGE-LENGTH", "websocket: message longer than #{max} bytes after inflation")
              end

              out.append_as_bytes(part)
            end
            unless @inflater.finished?
              rest = @inflater.flush_next_out
              unless rest.empty?
                if out.bytesize + rest.bytesize > max
                  raise Error.new("WEBSOCKET-MESSAGE-LENGTH", "websocket: message longer than #{max} bytes after inflation")
                end

                out.append_as_bytes(rest)
              end
            end
            position += SLICE
            break if @inflater.finished?
          end
          if @inflater.finished?
            consumed = @inflater.total_in - before
            remaining = payload.bytesize - consumed
            unless remaining == 0 || (remaining == 1 && payload.getbyte(consumed) == 0)
              raise Error.new("WEBSOCKET-DEFLATE", "websocket: trailing compressed data")
            end
            @inflater.reset
          else
            if @inflater.respond_to?(:sync_point?) && !@inflater.sync_point?
              raise Error.new("WEBSOCKET-DEFLATE", "websocket: missing flush boundary")
            end
            # Spinel has no sync_point?. The empty block must produce no bytes.
            unless @inflater.inflate(TAIL).empty?
              raise Error.new("WEBSOCKET-DEFLATE", "websocket: truncated compressed message")
            end
          end
        rescue Zlib::Error
          raise Error.new("WEBSOCKET-DEFLATE", "websocket: compressed message that does not inflate")
        end

        out
      end

      #: () -> void
      def close
        unless @deflater.closed?
          @deflater.reset
          @deflater.close
        end
        unless @inflater.closed?
          @inflater.reset
          @inflater.close
        end
        nil
      rescue Zlib::Error
        nil
      end

      # RFC 7692 7.2.1: deflates, ends with an empty stored block and
      # removes its last 4 bytes. FULL_FLUSH empties the window, so the
      # next message starts with no context.
      #: (String) -> String
      def deflate(payload)
        out = @deflater.deflate(payload, Zlib::FULL_FLUSH)
        out.byteslice(0, out.bytesize - 4)
      end

      #: (Integer) -> bool
      def deflate?(length)
        length >= MIN_LENGTH
      end

      SERVER_TAKEOVER = 0
      CLIENT_TAKEOVER = 1
      SERVER_BITS = 2
      CLIENT_BITS = 3
      PARAMETERS = ["server_no_context_takeover", "client_no_context_takeover", "server_max_window_bits", "client_max_window_bits"].freeze

      # The id of a parameter of an offer, or -1.
      #: (String, Integer, Integer) -> Integer
      def self.parameter(value, offset, length)
        index = 0
        while index < PARAMETERS.length
          return index if same?(PARAMETERS[index], value, offset, length)

          index += 1
        end
        -1
      end

      #: (String, String, Integer, Integer) -> bool
      def self.same?(name, value, offset, length)
        return false if name.bytesize != length

        index = 0
        while index < length
          return false if value.getbyte(offset + index) != name.getbyte(index)

          index += 1
        end
        true
      end

      #: (String, Integer, Integer) -> Integer
      def self.skip_value(value, position, stop)
        if value.getbyte(position) != 0x22
          after = skip_token(value, position, stop)
          raise Error.new("WEBSOCKET-EXTENSIONS", "websocket: missing parameter value") if position == after

          return after
        end

        position += 1
        while position < stop
          byte = value.getbyte(position)
          return position + 1 if byte == 0x22

          if byte == 0x5c
            position += 1
            break if position == stop

            byte = value.getbyte(position)
          end
          if (byte < 0x20 && byte != 0x09) || byte == 0x7f
            raise Error.new("WEBSOCKET-EXTENSIONS", "websocket: invalid quoted byte at #{position}")
          end
          position += 1
        end
        raise Error.new("WEBSOCKET-EXTENSIONS", "websocket: quoted-string with no closing quote")
      end

      #: (String, Integer, Integer) -> Integer
      def self.skip_ows(value, position, stop)
        position += 1 while position < stop && (value.getbyte(position) == 0x20 || value.getbyte(position) == 0x09)
        position
      end

      #: (String, Integer, Integer) -> Integer
      def self.skip_token(value, position, stop)
        while position < stop
          byte = value.getbyte(position)
          token = (byte >= 0x30 && byte <= 0x39) || (byte >= 0x41 && byte <= 0x5a) || (byte >= 0x61 && byte <= 0x7a) ||
            byte == 0x21 || (byte >= 0x23 && byte <= 0x27) || byte == 0x2a || byte == 0x2b || byte == 0x2d || byte == 0x2e ||
            byte == 0x5e || byte == 0x5f || byte == 0x60 || byte == 0x7c || byte == 0x7e
          break unless token

          position += 1
        end
        position
      end

    end
  end
end
