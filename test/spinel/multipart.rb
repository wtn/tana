# Driver for the Spinel build of the multipart parser. The output under
# Spinel is compared with the output under CRuby (rake spinel).

require "tana/multipart"
require "tana/multipart/form"

class PrintSink < Tana::Multipart::Sink
  def initialize
    @bytes = 0
  end

  def part(name, filename, content_type)
    @bytes = 0
    puts "  part [#{name}] filename [#{filename.nil? ? "-" : filename}] type [#{content_type.nil? ? "-" : content_type}]"
  end

  def data(bytes)
    @bytes += bytes.bytesize
  end

  def part_end
    puts "  end #{@bytes} bytes"
  end
end

def multipart(label, boundary, text, chunk)
  begin
    parser = Tana::Multipart.new(boundary, PrintSink.new)
    puts "multipart #{label} in chunks of #{chunk}"
    position = 0
    while position < text.bytesize
      parser.feed(text.byteslice(position, chunk))
      position += chunk
    end
    parser.finish
    puts "  #{parser.parts} parts, closed #{parser.closed?}"
  rescue Tana::Error => e
    puts "  #{e.rule}: #{e.message}"
  end
end

boundary = "----WebKitFormBoundary7MA4YWxkTrZu0gW"
form = "--" + boundary + "\r\n" \
  "Content-Disposition: form-data; name=\"title\"\r\n\r\ncafé au lait\r\n" \
  "--" + boundary + "\r\n" \
  "Content-Disposition: form-data; name=\"upload\"; filename=\"a%22b.bin\"\r\nContent-Type: application/octet-stream\r\n\r\n" \
  "line 1\r\n--not the boundary\r\n\r\n------WebKitFormBoundary7MA4YWxkTrZu0g\r\n" \
  "--" + boundary + "\r\n" \
  "Content-Disposition: form-data; name=\"empty\"; filename=\"\"\r\nContent-Type: application/octet-stream\r\n\r\n\r\n" \
  "--" + boundary + "--\r\n"

multipart("form", boundary, form, 100_000)
multipart("form", boundary, form, 1)
multipart("form", boundary, form, 7)
multipart("form", boundary, form, 41)
multipart("no parts", "b", "--b--\r\n", 100)
multipart("no crlf at the end", "b", "--b\r\nContent-Disposition: form-data; name=\"a\"\r\n\r\n1\r\n--b--", 3)
multipart("preamble", "b", "\r\n--b--\r\n", 100)
multipart("epilogue", "b", "--b--\r\nx", 100)
multipart("truncated", "b", "--b\r\nContent-Disposition: form-data; name=\"a\"\r\n\r\n1\r\n--b", 100)
multipart("padding", "b", "--b \r\n", 100)
multipart("fold", "b", "--b\r\nContent-Disposition: form-data; name=\"a\"\r\n ; filename=\"b\"\r\n\r\n1\r\n--b--\r\n", 100)
multipart("no disposition", "b", "--b\r\nContent-Type: text/plain\r\n\r\n1\r\n--b--\r\n", 100)
multipart("transfer encoding", "b", "--b\r\nContent-Disposition: form-data; name=\"a\"\r\nContent-Transfer-Encoding: base64\r\n\r\n1\r\n--b--\r\n", 100)
multipart("attachment", "b", "--b\r\nContent-Disposition: attachment; name=\"a\"\r\n\r\n1\r\n--b--\r\n", 100)
multipart("bad type", "b", "--b\r\nContent-Disposition: form-data; name=\"a\"\r\nContent-Type: text\r\n\r\n1\r\n--b--\r\n", 100)
multipart("long headers", "b", "--b\r\n" + ("x" * 5000), 100)
multipart("bad boundary", "a\"b", "--b--\r\n", 100)
multipart("long boundary", "a" * 71, "--b--\r\n", 100)

class CountFiles < Tana::Multipart::Sink
  attr_reader :bytes, :parts

  def initialize
    @bytes = 0
    @parts = 0
  end

  def part(name, filename, content_type)
    @parts += 1
  end

  def data(bytes)
    @bytes += bytes.bytesize
  end

  def part_end
  end
end

def form(label, text, chunk, field_limit, total_limit)
  files = CountFiles.new
  fields = Tana::Multipart::Form.new(files, field_limit, total_limit)
  begin
    parser = Tana::Multipart.new("b", fields)
    puts "form #{label} in chunks of #{chunk}"
    position = 0
    while position < text.bytesize
      parser.feed(text.byteslice(position, chunk))
      position += chunk
    end
    parser.finish
    i = 0
    while i < fields.count
      puts "  #{i}: [#{fields.name(i)}] = [#{fields.value(i)}]"
      i += 1
    end
    title = fields["title"]
    puts "  title [#{title.nil? ? "-" : title}] tags #{fields.values("tags[]").length} files #{files.parts} with #{files.bytes} bytes"
  rescue Tana::Error => e
    puts "  #{e.rule}: #{e.message}"
  end
end

fields = "--b\r\nContent-Disposition: form-data; name=\"title\"\r\n\r\ncafé au lait\r\n" \
  "--b\r\nContent-Disposition: form-data; name=\"tags[]\"\r\n\r\na\r\n" \
  "--b\r\nContent-Disposition: form-data; name=\"upload\"; filename=\"x.png\"\r\nContent-Type: image/png\r\n\r\n0123456789\r\n" \
  "--b\r\nContent-Disposition: form-data; name=\"tags[]\"\r\n\r\nb\r\nc\r\n" \
  "--b--\r\n"
form("fields", fields, 1000, 262_144, 1_048_576)
form("fields", fields, 1, 262_144, 1_048_576)
form("field limit", fields, 5, 8, 1_048_576)
form("total limit", fields, 5, 262_144, 20)
form("not utf-8", "--b\r\nContent-Disposition: form-data; name=\"a\"\r\n\r\n\xff\r\n--b--\r\n".b, 100, 262_144, 1_048_576)

unused = "--b\r\nContent-Disposition: form-data; name=\"a\"\r\n\r\n1\r\n" \
  "--b\r\nContent-Disposition: form-data; name=\"empty\"; filename=\"\"\r\nContent-Type: application/octet-stream\r\n\r\n"
form("unused file input", unused + "\r\n--b--\r\n", 3, 262_144, 1_048_576)
form("empty filename with data", unused + "x\r\n--b--\r\n", 3, 262_144, 1_048_576)

no_files = Tana::Multipart::Form.new
begin
  Tana::Multipart.new("b", no_files).feed(fields)
rescue Tana::Error => e
  puts "no files sink: #{e.rule}: #{e.message} (#{no_files.count} fields)"
end
