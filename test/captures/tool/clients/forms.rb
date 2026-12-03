# Requests of Ruby's net/http for the forms scenario of capture.rb.
#   ruby test/captures/tool/clients/forms.rb http://127.0.0.1:47381
require "net/http"
require "stringio"
require "uri"

base = ARGV.fetch(0)
pairs = [["q", "café au lait"], ["tags[]", "a&b"], ["pct", "100%"]]
name = "résumé \"final\" \\ x.txt"

def run(label)
  yield
rescue StandardError => e
  puts "#{label}: #{e.class}: #{e.message}"
end

def send_request(uri, request)
  Net::HTTP.start(uri.host, uri.port, read_timeout: 10) { |http| http.request(request) }
end

run("get") { Net::HTTP.get(URI("#{base}/ruby/get?#{URI.encode_www_form(pairs)}")) }
run("urlencoded") { Net::HTTP.post_form(URI("#{base}/ruby/urlencoded"), pairs) }
run("multipart") do
  uri = URI("#{base}/ruby/multipart")
  request = Net::HTTP::Post.new(uri)
  request.set_form([["title", "café"], ["upload", StringIO.new("file data\n"), { filename: name, content_type: "text/plain" }]], "multipart/form-data")
  send_request(uri, request)
end
run("string") do
  uri = URI("#{base}/ruby/string")
  request = Net::HTTP::Post.new(uri)
  request.body = "hello"
  send_request(uri, request)
end
run("cookie") do
  uri = URI("#{base}/ruby/cookie")
  request = Net::HTTP::Get.new(uri)
  request["cookie"] = "sid=31d4d96e; theme=\"dark\""
  send_request(uri, request)
end
run("range") do
  uri = URI("#{base}/ruby/range")
  request = Net::HTTP::Get.new(uri)
  request.range = 0..99
  send_request(uri, request)
end
