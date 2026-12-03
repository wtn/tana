require "test_helper"
require "tana/http2/connection"

# A client for Tana::HTTP2::Connection in memory: writes client frames into the
# engine, and collects the events and the frames the engine answers.
module ConnectionTest
  include TanaTest

  Frame = Tana::HTTP2::Frame
  Connection = Tana::HTTP2::Connection

  GET = [[":method", "GET"], [":scheme", "http"], [":authority", "example.com"], [":path", "/"]].freeze
  POST = [[":method", "POST"], [":scheme", "http"], [":authority", "example.com"], [":path", "/upload"]].freeze

  EVENT_NAMES = [:none, :headers, :data, :end_stream, :reset, :window, :refused, :goaway, :close].freeze

  class Peer
    # heads has the header blocks from the engine, decoded, as
    # [stream id, pairs].
    attr_reader :connection, :frames, :events, :encoder, :heads
    attr_accessor :now

    def initialize(**options)
      @connection = Tana::HTTP2::Connection.new(**options)
      @encoder = Tana::HTTP2::HPACK::Encoder.new
      @decoder = Tana::HTTP2::HPACK::Decoder.new
      @frames = []
      @events = []
      @heads = []
      @head = "".b
      @now = 100.0
      @pending = "".b
    end

    # The preface and the SETTINGS exchange. Forgets the frames and
    # events of the exchange.
    def start(settings = {})
      @connection.start(@now)
      payload = settings.map { |id, value| [id, value].pack("nN") }.join
      feed(Frame::PREFACE + frame_bytes(Frame::SETTINGS, 0, 0, payload))
      frame(Frame::SETTINGS, Frame::FLAG_ACK, 0, "")
      @frames.clear
      @events.clear
      @heads.clear
      self
    end

    def feed(bytes)
      @connection.receive(bytes, @now)
      drain
    end

    def tick(now)
      @now = now
      @connection.tick(now)
      drain
    end

    def drain
      while (code = @connection.next_event) != Connection::EVENT_NONE
        @events << [EVENT_NAMES[code], @connection.event_stream_id, @connection.event_error_code, @connection.event_rule]
      end
      @pending << @connection.take_output
      position = 0
      while (size = Frame.size(@pending, position, Frame::MAX_FRAME_SIZE)) > 0
        Frame.check(@pending, position)
        @frames << [
          Frame.type(@pending, position), Frame.flags(@pending, position), Frame.stream_id(@pending, position),
          @pending.byteslice(position + 9, size - 9),
        ]
        type = @frames.last[0]
        if type == Frame::HEADERS || type == Frame::CONTINUATION
          @head << @pending.byteslice(Frame.content_offset(@pending, position), Frame.content_length(@pending, position)) if type == Frame::HEADERS
          @head << @frames.last[3] if type == Frame::CONTINUATION
          if @frames.last[1] & Frame::FLAG_END_HEADERS != 0
            block = Tana::HTTP2::HPACK::Block.new
            @decoder.decode(@head, 0, @head.bytesize, block)
            @heads << [@frames.last[2], Array.new(block.count) { |i| [block.name(i), block.value(i)] }]
            @head = "".b
          end
        end
        position += size
      end
      @pending = @pending.byteslice(position, @pending.bytesize - position)
      self
    end

    def frame_bytes(type, flags, stream_id, payload)
      out = "".b
      Frame.write_header(out, payload.bytesize, type, flags, stream_id)
      out << payload.b
    end

    def frame(type, flags, stream_id, payload)
      feed(frame_bytes(type, flags, stream_id, payload))
    end

    def block(pairs)
      out = "".b
      @encoder.start(out)
      pairs.each { |name, value| @encoder.field(out, name, value) }
      out
    end

    def headers(stream_id, pairs, end_stream: true, end_headers: true)
      flags = (end_stream ? Frame::FLAG_END_STREAM : 0) | (end_headers ? Frame::FLAG_END_HEADERS : 0)
      frame(Frame::HEADERS, flags, stream_id, block(pairs))
    end

    def data(stream_id, bytes, end_stream: false)
      frame(Frame::DATA, end_stream ? Frame::FLAG_END_STREAM : 0, stream_id, bytes)
    end

    def rst_stream(stream_id, code)
      frame(Frame::RST_STREAM, 0, stream_id, [code].pack("N"))
    end

    def window_update(stream_id, increment)
      frame(Frame::WINDOW_UPDATE, 0, stream_id, [increment].pack("N"))
    end

    # The frames of one type from the engine, as [flags, stream id, payload].
    def sent(type)
      @frames.select { |frame| frame[0] == type }.map { |frame| frame.drop(1) }
    end

    def resets
      sent(Frame::RST_STREAM).map { |_, stream_id, payload| [stream_id, payload.unpack1("N")] }
    end

    # The error code of the GOAWAY from the engine, or nil.
    def goaway
      frame = sent(Frame::GOAWAY).last
      frame && frame[2].unpack("NN")
    end

    def event_names
      @events.map { |event| event.take(2) }
    end
  end

  def fields(pairs)
    block = Tana::HTTP2::HPACK::Block.new
    pairs.each { |name, value| block.add_strings(name, value) }
    Tana::Fields.new(block)
  end

  def started(settings = {}, **options)
    Peer.new(**options).start(settings)
  end
end
