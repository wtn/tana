# Driver for the Spinel build of the interface types, over a transport
# in memory. The output under Spinel is compared with the output under
# CRuby (rake spinel).

require "tana/body"
require "tana/error"
require "tana/fields"
require "tana/http2/hpack/block"
require "tana/request"
require "tana/response"
require "tana/transport"

class MemoryTransport < Tana::Transport
  def initialize(first, second)
    @first = first
    @second = second
    @reads = 0
    @cancelled = false
  end

  #: () -> String?
  def read
    @reads += 1
    return @first if @reads == 1
    return @second if @reads == 2

    nil
  end

  #: () -> Tana::Fields?
  def trailers
    block = Tana::HTTP2::HPACK::Block.new
    block.add_strings("x-checksum", "abc")
    Tana::Fields.new(block)
  end

  #: () -> bool
  def cancelled?
    @cancelled
  end

  def send_head(status, fields, end_stream)
    line = "head #{status} end #{end_stream}:"
    fields.each { |name, value| line = line + " " + name + "=" + value }
    puts line
  end

  def send_data(bytes, end_stream)
    puts "data #{bytes.bytesize} end #{end_stream}: #{bytes}"
  end

  def send_response(status, fields, body)
    send_head(status, fields, false)
    send_data(body, true)
  end

  def send_trailers(fields)
    line = "trailers:"
    fields.each { |name, value| line = line + " " + name + "=" + value }
    puts line
  end
end

class Finished
  def call(response)
    puts "callback status #{response.status} written #{response.written}"
  end
end

def request_for(transport, method, target, length)
  block = Tana::HTTP2::HPACK::Block.new
  block.add_strings(":method", method)
  block.add_strings(":scheme", "https")
  block.add_strings(":authority", "example.com")
  block.add_strings(":path", target)
  block.add_strings("accept", "text/html")
  block.add_strings("accept", "*/*")
  block.add_strings("cookie", "a=1")
  block.add_strings("cookie", "b=2")
  Tana::Request.new(Tana::Fields.new(block), Tana::Body.new(transport, length))
end

transport = MemoryTransport.new("hello ", "world")
request = request_for(transport, "POST", "/upload/1?kind=text&n=2", 11)
puts "#{request.request_method} #{request.scheme} #{request.authority} #{request.path} #{request.query}"
puts "accept #{request["accept"]} cookie #{request["cookie"]} absent #{request["x-absent"].nil?}"
puts "mixed case #{request["Accept"]}"
puts "length #{request.body.length} trailers before #{request.trailers.nil?}"
body = request.body.read_all
puts "body #{body} ended #{request.body.ended?}"
trailers = request.trailers
puts "trailer #{trailers["x-checksum"]}" if trailers

response = Tana::Response.new(transport, false)
response.status = 201
response["Content-Type"] = "text/plain"
response.add("Set-Cookie", "a=1")
response.add("set-cookie", "b=2")
response.set_cookie("__Host-session", "token", secure: true, http_only: true, same_site: :lax, max_age: 60)
response.delete_cookie("old", path: "/app", domain: "example.org")
puts "draining #{response.draining?}"
response.write("one ")
response.write("two")
response.trailers.add("x-checksum", "def")
response.finish
puts "finished #{response.finished?} written #{response.written}"

response = Tana::Response.new(transport, false)
response.on_finish(Finished.new)
response.deliver("whole body")

response = Tana::Response.new(transport, true)
response.deliver("no body for HEAD")

response = Tana::Response.new(transport, false)
response.status = 204
response.finish

response = Tana::Response.new(transport, false)
begin
  response["x upper"] = "1"
rescue Tana::Error => e
  puts "#{e.rule}: #{e.message}"
end
begin
  response["x-a"] = "a\nb"
rescue Tana::Error => e
  puts "#{e.rule}: #{e.message}"
end
response["connection"] = "close"
begin
  response.finish
rescue Tana::Error => e
  puts "#{e.rule}: #{e.message}"
end
response.fields.delete("connection")
response["content-length"] = "3"
begin
  response.write("abcd")
rescue Tana::Error => e
  puts "#{e.rule}: #{e.message}"
end

# Query, cookies and forms
def form_request(type, first, second)
  block = Tana::HTTP2::HPACK::Block.new
  block.add_strings(":method", "POST")
  block.add_strings(":scheme", "https")
  block.add_strings(":authority", "example.com")
  block.add_strings(":path", "/form?q=caf%C3%A9+au+lait&pct=100%")
  block.add_strings("content-type", type)
  block.add_strings("cookie", "sid=31d4d96e; nameless")
  Tana::Request.new(Tana::Fields.new(block), Tana::Body.new(MemoryTransport.new(first, second), -1))
end

def show_form(label, request)
  begin
    form = request.form
    line = "form #{label}: #{form.count}"
    i = 0
    while i < form.count
      line = line + " [" + form.name(i) + "=" + form.value(i) + "]"
      i += 1
    end
    puts line
  rescue Tana::Error => e
    puts "form #{label}: #{e.rule}: #{e.message}"
  end
end

request = form_request("application/x-www-form-urlencoded;charset=UTF-8", "title=caf%C3%A9&", "n=1")
puts "query #{request.query_params.count} q [#{request.query_params["q"]}] pct [#{request.query_params["pct"]}]"
sid = request.cookies["sid"]
puts "cookies #{request.cookies.count} sid [#{sid.nil? ? "-" : sid}] skipped #{request.cookies_skipped}"
type = request.content_type
puts "content-type #{type.essence} utf8 #{type.utf8?}" unless type.nil?
show_form("urlencoded", request)
show_form(
  "multipart",
  form_request(
    "multipart/form-data; boundary=b",
    "--b\r\nContent-Disposition: form-data; name=\"title\"\r\n\r\ncafé\r\n--b\r\nContent-Disposition: form-data; name=\"empty\"; filename=\"\"\r\n",
    "Content-Type: application/octet-stream\r\n\r\n\r\n--b\r\nContent-Disposition: form-data; name=\"n\"\r\n\r\n1\r\n--b--\r\n",
  ),
)
show_form("json", form_request("application/json", "{}", ""))
show_form("charset", form_request("application/x-www-form-urlencoded; charset=iso-8859-1", "a=1", ""))
show_form("not utf-8", form_request("application/x-www-form-urlencoded", "a=%FF", ""))
show_form("truncated", form_request("multipart/form-data; boundary=b", "--b\r\n", ""))
show_form("file", form_request("multipart/form-data; boundary=b", "--b\r\nContent-Disposition: form-data; name=\"f\"; filename=\"a\"\r\n\r\nx\r\n--b--", ""))
show_form("no boundary", form_request("multipart/form-data", "--b--", ""))
show_form("bad type", form_request("text/html;", "", ""))
