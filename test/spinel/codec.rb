# Driver for the Spinel build of the wire codecs. The output under
# Spinel is compared with the output under CRuby (rake spinel).

require "tana/error"
require "tana/http2/field_name"
require "tana/fields"
require "tana/http2/frame"
require "tana/http2/hpack/block"
require "tana/http2/hpack/decoder"
require "tana/http2/hpack/encoder"

def hex(text)
  [text.delete(" ")].pack("H*")
end

def unhex(bytes)
  bytes.unpack1("H*")
end

def show(label, block)
  line = label + ":"
  i = 0
  while i < block.count
    line = line + " " + block.name(i) + "=" + block.value(i)
    i += 1
  end
  puts line
end

def decode(label, decoder, wire)
  input = hex(wire)
  block = Tana::HTTP2::HPACK::Block.new
  begin
    count = decoder.decode(input, 0, input.bytesize, block)
    show("#{label} #{count} fields, table #{decoder.table.length}/#{decoder.table.size}", block)
  rescue Tana::Error => e
    puts "#{label}: #{e.rule}: #{e.message}"
  end
  block
end

# RFC 7541 C.3 and C.4
decoder = Tana::HTTP2::HPACK::Decoder.new
decode("C.3.1", decoder, "828684410f7777772e6578616d706c652e636f6d")
decode("C.3.2", decoder, "828684be58086e6f2d6361636865")
decode("C.3.3", decoder, "828785bf400a637573746f6d2d6b65790c637573746f6d2d76616c7565")
decoder = Tana::HTTP2::HPACK::Decoder.new
decode("C.4.1", decoder, "828684418cf1e3c2e5f23a6ba0ab90f4ff")
decode("C.4.2", decoder, "828684be5886a8eb10649cbf")
decode("C.4.3", decoder, "828785bf408825a849e95ba97d7f8925a849e95bb8e8b4bf")

# RFC 7541 C.6
decoder = Tana::HTTP2::HPACK::Decoder.new(max_table_size: 256)
decode("C.6.1", decoder, "488264025885aec3771a4b6196d07abe941054d444a8200595040b8166e082a62d1bff6e919d29ad171863c78f0b97c8e9ae82ae43d3")
decode("C.6.2", decoder, "4883640effc1c0bf")
decode("C.6.3", decoder, "88c16196d07abe941054d444a8200595040b8166e084a62d1bffc05a839bd9ab77ad94e7821dd7f2e6c7b335dfdfcd5b3960d5af27087f3672c1ab270fb5291f9587316065c003ed4ee5b1063d5007")

# Errors
decode("index 0", Tana::HTTP2::HPACK::Decoder.new, "80")
decode("index range", Tana::HTTP2::HPACK::Decoder.new, "be")
decode("string length", Tana::HTTP2::HPACK::Decoder.new, "410f 7777")
decode("EOS", Tana::HTTP2::HPACK::Decoder.new, "0001 61 861c7fffffffff")
decode("update count", Tana::HTTP2::HPACK::Decoder.new, "20 20 20 82")
decode("list size", Tana::HTTP2::HPACK::Decoder.new(max_header_list_size: 179), "828684410f7777772e6578616d706c652e636f6d")

# Encoder, RFC 7541 C.6, and a round trip
encoder = Tana::HTTP2::HPACK::Encoder.new(max_table_size: 256)
out = String.new(encoding: Encoding::BINARY)
encoder.start(out)
encoder.field(out, ":status", "302")
encoder.field(out, "cache-control", "private")
encoder.field(out, "date", "Mon, 21 Oct 2013 20:13:21 GMT")
encoder.field(out, "location", "https://www.example.com")
puts "encode C.6.1: #{unhex(out)}"
out = String.new(encoding: Encoding::BINARY)
encoder.max_table_size = 0
encoder.max_table_size = 256
encoder.start(out)
encoder.field(out, "cookie", "a=1")
encoder.field(out, "x-custom", "café")
encoder.field(out, "cookie", "b=2")
puts "encode updates: #{unhex(out)}"
block = decode("round trip", Tana::HTTP2::HPACK::Decoder.new, unhex(out))

table = Tana::HTTP2::HPACK::EncoderTable.new(4096)
lookup = Tana::HTTP2::HPACK::Block.new
lookup.add_strings("x-id", "first-aa")
lookup.add_strings("x-id", "absent")
table.add("x-id", "first-aa")
20.times { |i| table.add("x-id", i.to_s) }
table.add("x-id", "firstXaa")
puts "lookup: #{table.find_in_block(lookup, 0)} #{table.find_in_block(lookup, 1)} #{table.find_name("x-id")}"

# Fields
fields = Tana::Fields.new(block)
puts "cookie: #{fields["cookie"]}"
puts "x-custom bytes: #{fields["x-custom"].bytesize}"
puts "absent: #{fields["x-absent"].nil?}"
puts "include: #{fields.include?("cookie")} #{fields.include?("host")}"
fields.each { |name, value| puts "each #{name} #{value.bytesize}" }
block.add_strings("content-length", "1")
block.add_strings("content-length", "1")
begin
  fields.check
rescue Tana::Error => e
  puts "#{e.rule}: #{e.message}"
end

# Frames
wire = String.new(encoding: Encoding::BINARY)
Tana::HTTP2::Frame.write_settings(wire, 2)
Tana::HTTP2::Frame.write_setting(wire, Tana::HTTP2::Frame::SETTINGS_MAX_CONCURRENT_STREAMS, 100)
Tana::HTTP2::Frame.write_setting(wire, Tana::HTTP2::Frame::SETTINGS_INITIAL_WINDOW_SIZE, 1_048_576)
Tana::HTTP2::Frame.write_headers(wire, 1, out, false, 8)
Tana::HTTP2::Frame.write_data(wire, 1, "hello world", 6, 5, true)
Tana::HTTP2::Frame.write_ping(wire, true, "12345678", 0)
Tana::HTTP2::Frame.write_window_update(wire, 0, 65_535)
Tana::HTTP2::Frame.write_rst_stream(wire, 1, Tana::HTTP2::Frame::CANCEL)
Tana::HTTP2::Frame.write_goaway(wire, 1, Tana::HTTP2::Frame::NO_ERROR, "bye")
wire << hex("000004080000000001 00000000")
wire << hex("0000")
puts "wire: #{unhex(wire)}"
position = 0
while true
  size = Tana::HTTP2::Frame.size(wire, position, 16_384)
  break if size == 0

  line = "frame type #{Tana::HTTP2::Frame.type(wire, position)} flags #{Tana::HTTP2::Frame.flags(wire, position)} " \
    "stream #{Tana::HTTP2::Frame.stream_id(wire, position)} length #{Tana::HTTP2::Frame.length(wire, position)}"
  begin
    Tana::HTTP2::Frame.check(wire, position)
    type = Tana::HTTP2::Frame.type(wire, position)
    if type == Tana::HTTP2::Frame::SETTINGS
      i = 0
      while i < Tana::HTTP2::Frame.setting_count(wire, position)
        line = line + " #{Tana::HTTP2::Frame.setting_id(wire, position, i)}=#{Tana::HTTP2::Frame.setting_value(wire, position, i)}"
        i += 1
      end
    elsif type == Tana::HTTP2::Frame::DATA || type == Tana::HTTP2::Frame::HEADERS
      line = line + " content #{Tana::HTTP2::Frame.content_offset(wire, position) - position}+#{Tana::HTTP2::Frame.content_length(wire, position)}"
    end
  rescue Tana::Error => e
    line = line + " #{e.rule}"
  end
  puts line
  position += size
end
puts "left: #{wire.bytesize - position}"
begin
  Tana::HTTP2::Frame.size(hex("004001 00 00 00000001"), 0, 16_384)
rescue Tana::Error => e
  puts "#{e.rule}: #{e.message}"
end
