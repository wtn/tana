# Driver for the Spinel build of Tana::Server::HTTP1 alongside HTTP/2
# on one TCP listener: keep-alive GET, chunked POST + streaming response,
# WebSocket upgrade, and an HTTP/2 request.

require "socket"
require "tana/client"
require "tana/server"
require "tana/server/http1"
require "tana/websocket"
require "tana/websocket/decoder"

class App
  def call(request, response)
    if request.websocket?
      socket = response.accept_websocket(request)
      while true
        msg = socket.read
        break if msg.nil?

        socket.write("ws:" + msg)
      end
    elsif request.path == "/echo"
      response["content-type"] = "text/plain"
      response.write("echo:")
      response.write(request.body.read_all)
      response.finish
    else
      response["content-type"] = "text/plain"
      response.deliver("hi " + request.http_version + " " + request.path)
    end
  end
end

def read_until(socket, buf, marker)
  while true
    idx = buf.byteindex(marker)
    return idx unless idx.nil?

    buf.append_as_bytes(socket.readpartial(4096))
  end
end

server = Tana::Server.new(App.new)
server.config.health_path = "/up"
Tana::Server::HTTP1.enable(server)
port = server.listen_tcp("127.0.0.1", 0)
server.start
puts "listening #{port > 0}"

s = TCPSocket.new("127.0.0.1", port)
buf = String.new(encoding: Encoding::BINARY)
s.write("GET /a HTTP/1.1\r\nHost: example.test\r\nTE: gzip\r\nTE: Trailers\r\n\r\n")
idx = read_until(s, buf, "\r\n\r\n")
head = buf.byteslice(0, idx)
buf.bytesplice(0, idx + 4, "")
while buf.bytesize < 14
  buf.append_as_bytes(s.readpartial(4096))
end
body = buf.byteslice(0, 14)
buf.bytesplice(0, 14, "")
puts "get #{head.byteslice(0, head.byteindex("\r\n"))} #{body}"

s.write("POST /echo HTTP/1.1\r\nHost: example.test\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n4\r\ntana\r\n0\r\n\r\n")
idx = read_until(s, buf, "\r\n\r\n")
head2 = buf.byteslice(0, idx)
buf.bytesplice(0, idx + 4, "")
idx2 = read_until(s, buf, "0\r\n\r\n")
chunked_body = buf.byteslice(0, idx2 + 5)
puts "post #{head2.byteslice(0, head2.byteindex("\r\n"))} #{chunked_body.include?("echo:") && chunked_body.include?("tana")}"
s.close

probe = TCPSocket.new("127.0.0.1", port)
probe.write("HEAD /up HTTP/1.1\r\nHost: example.test\r\nContent-Length: 3\r\n\r\nabc")
reply = probe.read
puts "health #{reply.start_with?("HTTP/1.1 200")} #{reply.include?("connection: close")} #{reply.end_with?("\r\n\r\n")}"
probe.close

h2 = Tana::Client.tcp("127.0.0.1", port)
h2.start
res = h2.request("GET", "/b")
puts "h2 #{res.status} #{res.body}"
h2.close

sleep(0.1)
server.stop(1.0)
puts "stopped"

h1 = Tana::Server.new(App.new)
h1.config.protocol = :h1
Tana::Server::HTTP1.enable(h1)
h1_port = h1.listen_tcp("127.0.0.1", 0)
h1.start
http = TCPSocket.new("127.0.0.1", h1_port)
http.write("GET /a HTTP/1.1\r\nHost: example.test\r\nConnection: close\r\n\r\n")
puts "h1 only #{http.read.start_with?("HTTP/1.1 200")}"
http.close
preface = TCPSocket.new("127.0.0.1", h1_port)
preface.write(Tana::HTTP2::Frame::PREFACE)
puts "h1 refuses h2 #{preface.read.empty?}"
preface.close
h1.stop(1.0)
