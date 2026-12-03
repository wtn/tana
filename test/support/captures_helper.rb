require "test_helper"
require "tana/fields"
require "tana/http2/frame"
require "tana/http2/hpack/decoder"

# Replays the frames of a file written by test/captures/tool/capture.rb
# through Tana::HTTP2::Frame and Tana::HTTP2::HPACK::Decoder.
module CapturesTest
  include TanaTest

  # data is the request body; a capture outside the forms scenario has
  # zero bytes in place of a DATA payload over 64 bytes.
  Request = Struct.new(:connection, :stream_id, :fields, :frames, :data_length, :size_updates, :data, :chunks)

  class Replay
    attr_reader :requests, :frame_types, :settings, :table_sizes

    def initialize(path, acks: true)
      @acks = acks
      @requests = []
      @frame_types = Hash.new(0)
      # The first SETTINGS frame of each connection, as id => value.
      @settings = []
      # The dynamic table size of the decoder after each header block.
      @table_sizes = []
      @connection = 0
      @decoder = nil
      @block = nil
      @open = {}
      File.foreach(path, chomp: true) { |line| line(line) }
    end

    private

    def line(line)
      if line.start_with?("# connection ")
        @connection += 1
        @decoder = Tana::HTTP2::HPACK::Decoder.new
        @open = {}
        @settings << nil
      elsif line.start_with?("# ack header_table_size ")
        @decoder.max_table_size = Integer(line.split.last) if @acks
      elsif !line.start_with?("#") && !line.empty?
        frame(line)
      end
    end

    def frame(line)
      header, payload = line.split
      bytes = [header].pack("H*")
      if payload&.start_with?("*")
        bytes << ("\0" * Integer(payload.delete_prefix("*")))
      elsif payload
        bytes << [payload].pack("H*")
      end
      raise "#{line[0, 18]}: not one whole frame" unless Tana::HTTP2::Frame.size(bytes, 0, Tana::HTTP2::Frame::MIN_FRAME_SIZE) == bytes.bytesize

      Tana::HTTP2::Frame.check(bytes, 0)
      type = Tana::HTTP2::Frame.type(bytes, 0)
      flags = Tana::HTTP2::Frame.flags(bytes, 0)
      stream_id = Tana::HTTP2::Frame.stream_id(bytes, 0)
      @frame_types[type] += 1
      case type
      when Tana::HTTP2::Frame::SETTINGS
        first_settings(bytes) if flags & Tana::HTTP2::Frame::FLAG_ACK == 0
      when Tana::HTTP2::Frame::HEADERS
        @block = bytes.byteslice(Tana::HTTP2::Frame.content_offset(bytes, 0), Tana::HTTP2::Frame.content_length(bytes, 0))
        @frames = 1
        header_block(stream_id) if flags & Tana::HTTP2::Frame::FLAG_END_HEADERS != 0
      when Tana::HTTP2::Frame::CONTINUATION
        @block << bytes.byteslice(9, bytes.bytesize - 9)
        @frames += 1
        header_block(stream_id) if flags & Tana::HTTP2::Frame::FLAG_END_HEADERS != 0
      when Tana::HTTP2::Frame::DATA
        request = @open.fetch(stream_id)
        request.chunks << Tana::HTTP2::Frame.content_length(bytes, 0)
        request.data_length += Tana::HTTP2::Frame.content_length(bytes, 0)
        request.data << bytes.byteslice(Tana::HTTP2::Frame.content_offset(bytes, 0), Tana::HTTP2::Frame.content_length(bytes, 0))
      end
    end

    def first_settings(bytes)
      values = {}
      Tana::HTTP2::Frame.setting_count(bytes, 0).times do |i|
        id = Tana::HTTP2::Frame.setting_id(bytes, 0, i)
        value = Tana::HTTP2::Frame.setting_value(bytes, 0, i)
        Tana::HTTP2::Frame.check_setting(id, value)
        values[id] = value
      end
      @settings[-1] ||= values
    end

    def header_block(stream_id)
      block = Tana::HTTP2::HPACK::Block.new
      @decoder.decode(@block, 0, @block.bytesize, block)
      request = Request.new(@connection, stream_id, Tana::Fields.new(block), @frames, 0, size_updates(@block), "".b, [])
      @open[stream_id] = request
      @requests << request
      @table_sizes << @decoder.table.size
    end

    # The dynamic table size updates at the start of a header block.
    def size_updates(block)
      updates = []
      position = 0
      while position < block.bytesize && block.getbyte(position) & 0xe0 == 0x20
        value = block.getbyte(position) & 0x1f
        position += 1
        if value == 0x1f
          shift = 0
          loop do
            byte = block.getbyte(position)
            position += 1
            value += (byte & 0x7f) << shift
            shift += 7
            break if byte < 0x80
          end
        end
        updates << value
      end
      updates
    end
  end

  # The captures where nginx sent no dynamic table size update after it
  # acknowledged a lowered SETTINGS_HEADER_TABLE_SIZE.
  NO_SIZE_UPDATE = ["nginx-table-size-0", "nginx-resize"].freeze

  # acks: false leaves the table size of the decoder at 4096, as Tana
  # does, where the capture server lowered SETTINGS_HEADER_TABLE_SIZE.
  def replay(name, acks: !NO_SIZE_UPDATE.include?(name))
    Replay.new(File.join(CAPTURES, "#{name}.txt"), acks: acks)
  end

  def pairs(fields)
    Array.new(fields.count) { |i| [fields.name(i), fields.value(i)] }
  end
end
