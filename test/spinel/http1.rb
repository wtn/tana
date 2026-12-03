# Driver for the Spinel build of Tana::HTTP1::Request and
# Tana::HTTP1::Chunked (IO-free HTTP/1.1 parsers).

require "tana/fields"
require "tana/http1/chunked"
require "tana/http1/request"
require "tana/http2/request_fields"

raw = "POST /items?a=1 HTTP/1.1\r\nHost: example.test\r\nTransfer-Encoding: chunked\r\n\r\n"
size = Tana::HTTP1::Request.size(raw)
parser = Tana::HTTP1::Request.new
parser.parse(raw, size, "http")
fields = Tana::Fields.new(parser.block)
Tana::HTTP2::RequestFields.check(fields)
puts "req #{parser.version} #{fields[":method"]} #{fields[":path"]} chunked=#{parser.chunked?} ka=#{parser.keep_alive?}"

# These fields share a lookup key.
raw = "GET / HTTP/1.1\r\nHost: example.test\r\nSec-Fetch-Mode: cors\r\nSEC-FETCH-SITE: same-origin\r\n\r\n"
parser.parse(raw, raw.bytesize, "http")
fields = Tana::Fields.new(parser.block)
puts "fetch #{fields["sec-fetch-mode"]} #{fields["sec-fetch-site"]}"

decoder = Tana::HTTP1::Chunked.new(1024)
wire = "5\r\nhello\r\n6\r\n world\r\n0\r\nX-Check: ok\r\n\r\n"
consumed = decoder.feed(wire)
trailers = decoder.trailers
puts "chunked #{consumed} done=#{decoder.done?} data=#{decoder.take_data} trailer=#{trailers ? trailers["x-check"] : ""}"
