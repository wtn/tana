# Driver for the Spinel build of the protocol engine. The output under
# Spinel is compared with the output under CRuby (rake spinel).

require "tana/http2/connection"

EVENT_NAMES = ["none", "headers", "data", "end_stream", "reset", "window", "refused", "goaway", "close"].freeze

def hex(text)
  [text.delete(" ")].pack("H*")
end

def block_of(encoder, names, values)
  out = String.new(encoding: Encoding::BINARY)
  encoder.start(out)
  i = 0
  while i < names.length
    encoder.field(out, names[i], values[i])
    i += 1
  end
  out
end

def frame(type, flags, stream_id, payload)
  out = String.new(encoding: Encoding::BINARY)
  Tana::HTTP2::Frame.write_header(out, payload.bytesize, type, flags, stream_id)
  out.append_as_bytes(payload)
  out
end

def response_fields(name, value)
  block = Tana::HTTP2::HPACK::Block.new
  block.add_strings(name, value)
  Tana::Fields.new(block)
end

# Prints the events and the output of the connection, and answers each
# complete request.
def drain(connection)
  while true
    code = connection.next_event
    break if code == Tana::HTTP2::Connection::EVENT_NONE

    id = connection.event_stream_id
    puts "event #{EVENT_NAMES[code]} stream #{id} code #{connection.event_error_code} rule #{connection.event_rule}"
    stream = connection.stream(id)
    next if stream.nil?

    if code == Tana::HTTP2::Connection::EVENT_HEADERS
      line = "  fields:"
      stream.fields.each { |name, value| line = line + " " + name + "=" + value }
      puts line
      puts "  content-length #{stream.content_length} tunnel #{stream.tunnel}"
    elsif code == Tana::HTTP2::Connection::EVENT_DATA
      body = connection.take_body(stream)
      puts "  body #{body.bytesize} bytes"
      connection.consume(id, body.bytesize)
    elsif code == Tana::HTTP2::Connection::EVENT_END_STREAM
      trailers = stream.trailers
      puts "  trailer x-checksum=#{trailers["x-checksum"]}" if trailers
      connection.send_head(id, 200, response_fields("content-type", "text/plain"), false)
      accepted = connection.send_data(id, "hello world", 0, 11, true)
      puts "  response accepted #{accepted} bytes"
    end
  end
  output = connection.take_output
  position = 0
  while true
    size = Tana::HTTP2::Frame.size(output, position, 16_777_215)
    break if size == 0

    puts "out type #{Tana::HTTP2::Frame.type(output, position)} flags #{Tana::HTTP2::Frame.flags(output, position)} " \
      "stream #{Tana::HTTP2::Frame.stream_id(output, position)} #{output.byteslice(position + 9, size - 9).unpack1("H*")}"
    position += size
  end
end

GET_NAMES = [":method", ":scheme", ":authority", ":path"].freeze
GET_VALUES = ["GET", "http", "example.com", "/"].freeze
POST_VALUES = ["POST", "http", "example.com", "/upload"].freeze

def feed(label, connection, bytes, now)
  puts "-- #{label}"
  connection.receive(bytes, now)
  drain(connection)
end

connection = Tana::HTTP2::Connection.new(initial_window_size: 1000, connection_window_size: 65_535)
encoder = Tana::HTTP2::HPACK::Encoder.new
connection.start(100.0)
puts "deadline #{connection.next_deadline}"
feed("preface", connection, Tana::HTTP2::Frame::PREFACE + frame(Tana::HTTP2::Frame::SETTINGS, 0, 0, hex("0004 00000008")), 100.0)
feed("settings ack", connection, frame(Tana::HTTP2::Frame::SETTINGS, 1, 0, ""), 100.5)
puts "deadline #{connection.next_deadline}"
feed("get", connection, frame(Tana::HTTP2::Frame::HEADERS, 5, 1, block_of(encoder, GET_NAMES + ["accept"], GET_VALUES + ["*/*"])), 101.0)
feed("window", connection, frame(Tana::HTTP2::Frame::WINDOW_UPDATE, 0, 1, hex("00000064")), 101.0)
feed("post", connection, frame(Tana::HTTP2::Frame::HEADERS, 4, 3, block_of(encoder, GET_NAMES + ["content-length"], POST_VALUES + ["700"])), 102.0)
feed("data", connection, frame(Tana::HTTP2::Frame::DATA, 0, 3, "a" * 600), 102.0)
feed("data and trailers", connection, frame(Tana::HTTP2::Frame::DATA, 0, 3, "b" * 100) + frame(Tana::HTTP2::Frame::HEADERS, 5, 3, block_of(encoder, ["x-checksum"], ["abc"])), 102.0)
feed("underscore", connection, frame(Tana::HTTP2::Frame::HEADERS, 5, 5, block_of(encoder, GET_NAMES + ["x_under"], GET_VALUES + ["1"])), 103.0)
feed("uppercase", connection, frame(Tana::HTTP2::Frame::HEADERS, 5, 7, block_of(encoder, GET_NAMES + ["X-Upper"], GET_VALUES + ["1"])), 103.0)
feed("connect", connection, frame(Tana::HTTP2::Frame::HEADERS, 4, 9, block_of(encoder, GET_NAMES + [":protocol"], ["CONNECT", "https", "example.com", "/cable", "websocket"])), 104.0)
feed("reset", connection, frame(Tana::HTTP2::Frame::RST_STREAM, 0, 9, hex("00000008")), 104.0)
feed("ping", connection, frame(Tana::HTTP2::Frame::PING, 0, 0, "12345678"), 105.0)
feed("zero increment", connection, frame(Tana::HTTP2::Frame::WINDOW_UPDATE, 0, 11, hex("00000000")) + frame(Tana::HTTP2::Frame::WINDOW_UPDATE, 0, 1, hex("00000000")), 105.0)
connection.goaway
connection.goaway_final
puts "-- goaway"
drain(connection)
feed("compression error", connection, frame(Tana::HTTP2::Frame::HEADERS, 5, 13, hex("80")), 106.0)
puts "closed #{connection.closed?} streams #{connection.stream_count} last #{connection.last_stream_id}"

policy = Tana::HTTP2::Connection.new
policy.start(10.0)
encoder = Tana::HTTP2::HPACK::Encoder.new
feed("policy", policy, Tana::HTTP2::Frame::PREFACE + frame(Tana::HTTP2::Frame::SETTINGS, 0, 0, ""), 10.0)
feed("default port", policy, frame(Tana::HTTP2::Frame::HEADERS, 5, 1, block_of(encoder, GET_NAMES + ["host"], GET_VALUES + ["EXAMPLE.com:80"])), 10.0)
feed("mismatch", policy, frame(Tana::HTTP2::Frame::HEADERS, 5, 3, block_of(encoder, GET_NAMES + ["host"], GET_VALUES + ["example.com:443"])), 10.0)
feed("tunnel", policy, frame(Tana::HTTP2::Frame::HEADERS, 4, 5, block_of(encoder, [":method", ":authority"], ["CONNECT", "example.com:443"])), 10.0)

slow = Tana::HTTP2::Connection.new(settings_timeout: 2.0)
slow.start(10.0)
slow.take_output
slow.tick(11.0)
puts "closed #{slow.closed?}"
slow.tick(12.0)
puts "-- settings timeout"
drain(slow)
