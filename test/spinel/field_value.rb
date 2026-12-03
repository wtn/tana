# Driver for the Spinel build of the field value parsers. The output
# under Spinel is compared with the output under CRuby (rake spinel).

require "tana/error"
require "tana/field_value/accept"
require "tana/field_value/address"
require "tana/field_value/content_disposition"
require "tana/field_value/content_type"
require "tana/field_value/forwarded"
require "tana/field_value/range"
require "tana/field_value/x_forwarded_for"

def text(value)
  value.nil? ? "-" : value
end

def forwarded(parser, value)
  begin
    count = parser.parse(value)
    puts "forwarded #{value}: #{count} elements"
    i = count - 1
    while i >= 0
      puts "  #{i}: for #{text(parser.for(i))} by #{text(parser.by(i))} proto #{text(parser.proto(i))} " \
        "host #{text(parser.host(i))} address #{text(parser.for_address(i))}"
      i -= 1
    end
  rescue Tana::Error => e
    puts "forwarded #{value}: #{e.rule}: #{e.message} (count #{parser.count})"
  end
end

def x_forwarded_for(parser, value)
  begin
    count = parser.parse(value)
    line = "x-forwarded-for #{value}: #{count}"
    i = count - 1
    while i >= 0
      line = line + " " + parser.address(i)
      i -= 1
    end
    puts line
  rescue Tana::Error => e
    puts "x-forwarded-for #{value}: #{e.rule}: #{e.message} (count #{parser.count})"
  end
end

def address(value)
  puts "address #{value}: ipv4 #{Tana::FieldValue::Address.ipv4?(value, 0, value.bytesize)} " \
    "ipv6 #{Tana::FieldValue::Address.ipv6?(value, 0, value.bytesize)}"
end

# Addresses
address("127.0.0.1")
address("255.255.255.255")
address("256.1.1.1")
address("01.2.3.4")
address("1.2.3")
address("::")
address("::1")
address("1::")
address("2001:db8::192.0.2.1")
address("1:2:3:4:5:6:7:8")
address("1:2:3:4:5:6:7:8:9")
address(":::")
address("1::2::3")
address("fe80::1%25en0")
puts "range: #{Tana::FieldValue::Address.ipv6?("for=\"[2001:db8::1]:4711\"", 6, 11)}"

# Forwarded: one parser for the values, as the server uses it
parser = Tana::FieldValue::Forwarded.new
forwarded(parser, "proto=http;host=\"127.0.0.1:47381\";for=127.0.0.1")
forwarded(parser, "for=127.0.0.1;proto=http;host=\"127.0.0.1:47382\"")
forwarded(parser, "for=\"[::1]\";proto=http;host=\"[::1]:8081\"")
forwarded(parser, "for=192.0.2.60, for=\"[2001:db8::1]:4711\",proto=http;host=\"127.0.0.1:29293\";for=127.0.0.1")
forwarded(parser, "For=\"[2001:db8:cafe::17]:4711\"")
forwarded(parser, "for=192.0.2.60;proto=http;by=203.0.113.43")
forwarded(parser, "for=_hidden, for=unknown;secret=\"a b\", by=\"192.0.2.43:_p\";PROTO=https")
forwarded(parser, "proto=https")
forwarded(parser, "")
forwarded(parser, "for=192.0.2.1,")
forwarded(parser, "for=192.0.2.1;")
forwarded(parser, "for = 192.0.2.1")
forwarded(parser, "for=\"[::1]")
forwarded(parser, "for=\"[::1\\]\"")
forwarded(parser, "for=\"_café\"")
forwarded(parser, "for=192.0.2.1;FOR=192.0.2.2")
forwarded(parser, "for=::1;proto=http")
forwarded(parser, "for=example.test")
forwarded(parser, "proto=HTTP")
forwarded(parser, "host=\"a b\"")
forwarded(parser, (["for=192.0.2.1"] * 17).join(","))
forwarded(parser, "for=\"_" + ("x" * 2042) + "\"")
forwarded(parser, "by=_proxy")

# X-Forwarded-For
list = Tana::FieldValue::XForwardedFor.new
x_forwarded_for(list, "192.0.2.1")
x_forwarded_for(list, "192.0.2.1, 198.51.100.2")
x_forwarded_for(list, "203.0.113.9,2001:db8::7 ,\t10.0.0.2")
x_forwarded_for(list, "192.0.2.1,")
x_forwarded_for(list, "192.0.2.1:8080")
x_forwarded_for(list, "[2001:db8::1]")
x_forwarded_for(list, "unknown")
x_forwarded_for(list, (["192.0.2.1"] * 17).join(","))
x_forwarded_for(list, "192.0.2.1," + (" " * 2040))
x_forwarded_for(list, "::1")

# Content-Type
def content_type(parser, value)
  begin
    count = parser.parse(value)
    line = "content-type #{value}: #{parser.essence} (#{parser.type}, #{parser.subtype}) utf8 #{parser.utf8?}"
    i = 0
    while i < count
      line = line + " [" + parser.parameter_name(i) + "=" + parser.parameter_value(i) + "]"
      i += 1
    end
    puts line + " charset " + text(parser.charset) + " boundary " + text(parser.boundary)
  rescue Tana::Error => e
    puts "content-type #{value}: #{e.rule}: #{e.message} (count #{parser.count}, essence [#{parser.essence}])"
  end
end

type = Tana::FieldValue::ContentType.new
content_type(type, "application/json")
content_type(type, "Text/HTML;Charset=UTF-8")
content_type(type, "application/json; charset=utf-8")
content_type(type, "multipart/form-data; boundary=----WebKitFormBoundary7MA4YWxkTrZu0gW")
content_type(type, "multipart/form-data; boundary=\"a b:c\";charset=\"\"")
content_type(type, "text/plain;charset=iso-8859-1")
content_type(type, "text/plain;charset=x-Unicode20UTF8")
content_type(type, "application/vnd.api+json \t;\t profile=x")
content_type(type, "")
content_type(type, "text")
content_type(type, "text/html, text/plain")
content_type(type, "text/html ")
content_type(type, "text/html;")
content_type(type, "text/html;charset")
content_type(type, "text/html;charset=utf-8;CHARSET=utf-8")
content_type(type, "text/html;charset=\"utf-8")
content_type(type, "text/html;x=\"a\\\"b\"")
content_type(type, "text/html;p0=0;p1=1;p2=2;p3=3;p4=4;p5=5;p6=6;p7=7;p8=8")
content_type(type, "text/html;x=" + ("a" * 245))

# Range
def range(parser, value, size)
  begin
    kind = parser.parse(value)
    puts "range #{value}: kind #{kind} first #{parser.first} last #{parser.last} suffix #{parser.suffix} " \
      "of #{size}: #{parser.satisfiable?(size)} offset #{parser.offset(size)} length #{parser.length(size)}"
  rescue Tana::Error => e
    puts "range #{value}: #{e.rule}: #{e.message} (kind #{parser.kind})"
  end
end

ranges = Tana::FieldValue::Range.new
range(ranges, "bytes=0-499", 10_000)
range(ranges, "bytes=500-999", 600)
range(ranges, "bytes=9500-", 10_000)
range(ranges, "bytes=9500-", 9500)
range(ranges, "bytes=-500", 10_000)
range(ranges, "bytes=-500", 100)
range(ranges, "bytes=-500", 0)
range(ranges, "bytes=-0", 100)
range(ranges, "BYTES=0-0", 1)
range(ranges, "bytes=0-999999999999999999", 5)
range(ranges, "bytes=0-1000000000000000000", 5)
range(ranges, "bytes=0-0,-1", 10_000)
range(ranges, "bytes=0-999, 4500-5499, -1000", 10_000)
range(ranges, "items=0-5", 10)
range(ranges, "bytes=5-4", 10)
range(ranges, "", 10)
range(ranges, "bytes=", 10)
range(ranges, "bytes=0-1x", 10)
range(ranges, "bytes= 0-1", 10)
range(ranges, "bytes=0-1,", 10)
range(ranges, "items=a b", 10)
range(ranges, "bytes=0-1" + (",0-1" * 63), 10)

# Accept
def accept(parser, value)
  begin
    count = parser.parse(value)
    line = "accept #{value}: #{count}"
    i = 0
    while i < count
      line = line + " [" + parser.range(i) + " " + parser.quality(i).to_s + (parser.parameters?(i) ? " p" : "") + "]"
      i += 1
    end
    puts line
    puts "  html #{parser.quality_of("text/html")} json #{parser.quality_of("application/json")} png #{parser.quality_of("image/png")} " \
      "best #{text(parser.best(["application/json", "text/html", "image/png"]))}"
  rescue Tana::Error => e
    puts "accept #{value}: #{e.rule}: #{e.message} (count #{parser.count})"
  end
end

media = Tana::FieldValue::Accept.new
accept(media, "*/*")
accept(media, "application/json")
accept(media, "text/html,application/xhtml+xml,application/xml;q=0.9,image/jxl,image/avif,image/webp,image/apng,*/*;q=0.8,application/signed-exchange;v=b3;q=0.7")
accept(media, "image/jxl,image/avif,image/webp,image/apng,image/svg+xml,image/*,*/*;q=0.8")
accept(media, "text/*;q=0.3, text/plain;q=0.7, text/plain;format=flowed, text/plain;format=fixed;q=0.4, */*;q=0.5")
accept(media, "a/b;q=0, c/d;q=0.001, e/f;Q=1.000, Text/HTML;q=1.")
accept(media, "*/*, text/html;q=0")
accept(media, "text/css")
accept(media, "")
accept(media, "a/b,,c/d")
accept(media, "*/html")
accept(media, "text/html;q=1.5")
accept(media, "text/html;q=0.1234")
accept(media, "text/html;q=0.5;q=0.5")
accept(media, "text/html;x=\"1")
accept(media, "text/html;")
accept(media, (["a/b"] * 33).join(","))

# Content-Disposition
def disposition(parser, value)
  begin
    parser.parse(value)
    puts "content-disposition #{value}: name [#{parser.name}] filename [#{text(parser.filename)}]"
  rescue Tana::Error => e
    puts "content-disposition #{value}: #{e.rule}: #{e.message} (name [#{parser.name}])"
  end
end

part = Tana::FieldValue::ContentDisposition.new
disposition(part, "form-data; name=\"user\"")
disposition(part, "form-data; name=\"upload\"; filename=\"report.pdf\"")
disposition(part, "Form-Data;NAME=\"a\";\tFileName=\"\"")
disposition(part, "form-data; name=\"a%22b\"; filename=\"x%0D%0Ay 100%.txt\"")
disposition(part, "form-data; name=\"tags[]\"; filename=\"C:\\dir\\a b;c=d.txt\"")
disposition(part, "form-data; name=\"café\"")
disposition(part, "attachment; name=\"a\"")
disposition(part, "form-data")
disposition(part, "form-data; name=\"a\"; name=\"b\"")
disposition(part, "form-data; name=\"a\"; size=\"1\"")
disposition(part, "form-data; name=a")
disposition(part, "form-data; name=\"a")
disposition(part, "form-data; name=\"\xff\"".b)
disposition(part, "form-data; name=\"" + ("a" * 1007) + "\"")
