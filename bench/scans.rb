# Median nanoseconds per operation after warm-up. Run with ruby -Ilib bench/scans.rb.

require "tana/field_value/x_forwarded_for"
require "tana/http1/request"
require "tana/websocket/deflate"

def measure_scan(label, count, &work)
  count.times(&work)
  samples = Array.new(5) do
    start = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    count.times(&work)
    (Process.clock_gettime(Process::CLOCK_MONOTONIC) - start) * 1e9 / count
  end
  puts format("%-28s %9.1f ns", label, samples.sort[2])
end

request = Tana::HTTP1::Request
parser = request.new
[16, 1024].each do |size|
  head = "GET /items HTTP/1.1\r\nHost: example.test\r\nUser-Agent: curl/8.7\r\nCookie: #{"x" * size}\r\n\r\n".b
  count = size == 16 ? 12_000 : 1_500
  measure_scan("Find end, #{size} B cookie", count) { request.size(head) }
  measure_scan("Find and parse, #{size} B cookie", count) { parser.parse(head, request.size(head), "http") }
end

xff = Tana::FieldValue::XForwardedFor.new
addresses = "192.0.2.1, 2001:db8::1234, 198.51.100.2".b
measure_scan("X-Forwarded-For", 10_000) { xff.parse(addresses) }

quoted = ('"' + "x" * 128 + '"').b
measure_scan("Quoted WebSocket parameter", 10_000) { Tana::WebSocket::Deflate.skip_value(quoted, 0, quoted.bytesize) }
