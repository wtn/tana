# Measures the protocol engine and the interface types with no socket
# and no thread: microseconds and objects per request for a GET with a
# small response.
#
#   ruby -Ilib bench/engine.rb

require "tana/http2/connection"
require "tana/request"
require "tana/response"
require "tana/body"

# The transport of one stream, straight onto the engine.
class EngineTransport
  def initialize(connection, stream_id)
    @connection = connection
    @stream_id = stream_id
  end

  def read = nil
  def trailers = nil
  def cancelled? = false

  def send_head(status, fields, end_stream)
    @connection.send_head(@stream_id, status, fields, end_stream)
  end

  def send_data(bytes, end_stream)
    @connection.send_data(@stream_id, bytes, 0, bytes.bytesize, end_stream)
  end

  def send_response(status, fields, body)
    send_head(status, fields, false)
    send_data(body, true)
  end
end

BODY = ("x" * 102_400).freeze
CONTENT_TYPE = "content-type".freeze
TEXT = "text/plain".freeze
OK = "ok".freeze

def serve(connection, input, large)
  connection.receive(input, 0.0)
  while (code = connection.next_event) != Tana::HTTP2::Connection::EVENT_NONE
    next unless code == Tana::HTTP2::Connection::EVENT_END_STREAM

    id = connection.event_stream_id
    stream = connection.stream(id)
    transport = EngineTransport.new(connection, id)
    request = Tana::Request.new(stream.fields, Tana::Body.new(transport, -1))
    response = Tana::Response.new(transport, false)
    request.path
    response[CONTENT_TYPE] = TEXT
    response.deliver(large ? BODY : OK)
  end
  connection.take_output
end

def measure(label, large)
  connection = Tana::HTTP2::Connection.new(reset_limit: 1 << 30)
  connection.start(0.0)
  encoder = Tana::HTTP2::HPACK::Encoder.new
  preface = Tana::HTTP2::Frame::PREFACE.dup
  Tana::HTTP2::Frame.write_settings(preface, 1)
  Tana::HTTP2::Frame.write_setting(preface, Tana::HTTP2::Frame::SETTINGS_INITIAL_WINDOW_SIZE, 0x7fffffff)
  Tana::HTTP2::Frame.write_settings_ack(preface)
  Tana::HTTP2::Frame.write_window_update(preface, 0, 0x7fff0000)
  connection.receive(preface, 0.0)
  connection.take_output
  requests = Array.new(40_000) do |i|
    block = "".b
    [[":method", "GET"], [":scheme", "http"], [":authority", "localhost"], [":path", "/small"]].each { |name, value| encoder.field(block, name, value) }
    out = "".b
    Tana::HTTP2::Frame.write_headers(out, (i * 2) + 1, block, true, 16_384)
    Tana::HTTP2::Frame.write_window_update(out, 0, 200_000) if large
    out
  end
  warm = requests.shift(5000)
  warm.each { |input| serve(connection, input, large) }
  GC.start
  GC.disable
  objects = GC.stat(:total_allocated_objects)
  started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
  count = large ? 5000 : requests.length
  count.times { |i| serve(connection, requests[i], large) }
  seconds = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
  objects = GC.stat(:total_allocated_objects) - objects
  GC.enable
  puts format("%-22s %7.2f us per request, %5.1f objects per request", label, seconds * 1_000_000 / count, objects.fdiv(count))
end

puts RUBY_DESCRIPTION
measure("GET, 2-byte response", false)
