# Driver for the Spinel build of WebSockets over HTTP/1.1
# (Tana::Server::Upgrade) on a TCP listener: one handshake, one echoed message and the
# close, with a client in the same program, and one refused request.

require "socket"
require "tana/server"
require "tana/server/upgrade"
require "tana/websocket"
require "tana/websocket/decoder"

# Values from the app thread, which the main thread prints in a fixed order.
CLOSED = Queue.new

class Echo
  def call(request, response)
    socket = response.accept_websocket(request)
    while true
      message = socket.read
      break if message.nil?

      socket.write("echo " + message + " on " + request.path)
    end
    CLOSED << socket.close_code
  end
end

def head_of(socket)
  head = String.new(encoding: Encoding::BINARY)
  until head.include?("\r\n\r\n")
    head.append_as_bytes(socket.readpartial(4096))
  end
  head
end

server = Tana::Server.new(Echo.new)
Tana::Server::Upgrade.enable(server)
port = server.listen_tcp("127.0.0.1", 0)
server.start
puts "listening #{port > 0}"

client = TCPSocket.new("127.0.0.1", port)
client.write("GET /cable HTTP/1.1\r\nHost: example.test\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n" \
             "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n\r\n")
head = head_of(client)
finish = head.index("\r\n\r\n")
puts "status #{head.byteslice(0, head.index("\r\n"))}"
puts "accept #{head.include?("sec-websocket-accept: s3pPLMBiTxaQ9kYGzzhZRbK+xOo=\r\n")}"
decoder = Tana::WebSocket::Decoder.new(65_536, false)
decoder.feed(head.byteslice(finish + 4, head.bytesize - finish - 4))
key = "\x37\xfa\x21\x3d".b
client.write(Tana::WebSocket.append_masked(String.new(encoding: Encoding::BINARY), Tana::WebSocket::TEXT, "hi", true, key))
event = decoder.next_event
while event == Tana::WebSocket::Decoder::NONE
  decoder.feed(client.readpartial(4096))
  event = decoder.next_event
end
puts "event #{event} payload #{decoder.payload}"
client.write(Tana::WebSocket.append_masked(String.new(encoding: Encoding::BINARY), Tana::WebSocket::CLOSE, "\x03\xe8".b, true, key))
event = decoder.next_event
while event == Tana::WebSocket::Decoder::NONE
  decoder.feed(client.readpartial(4096))
  event = decoder.next_event
end
puts "event #{event} code #{decoder.close_code}"
puts "app close #{CLOSED.pop}"
client.close

plain = TCPSocket.new("127.0.0.1", port)
plain.write("GET / HTTP/1.1\r\nHost: example.test\r\n\r\n")
answer = head_of(plain)
puts "plain #{answer.byteslice(0, answer.index("\r\n"))} #{answer.include?("upgrade: HTTP/2.0\r\n")}"
plain.close
sleep(0.2)
server.stop(1.0)
puts "stopped"
