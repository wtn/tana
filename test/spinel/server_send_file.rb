require "socket"
require "tana/server"
require "tana/server/http1"

class FileApp
  PATH = "lib/tana/server/http1.rb"

  def call(request, response)
    if request.path == "/ping"
      response.deliver("ok")
      return
    end

    File.open(PATH, "rb") do |file|
      offset = 0
      length = File.size(PATH)
      if request.path == "/range"
        response.status = 206
        response["content-range"] = "bytes 37-8228/#{length}"
        offset = 37
        length = 8192
      end
      response["content-length"] = length.to_s
      raise "copy unavailable" unless response.send_file_body(file, offset, length)
    end
  end
end

def check(socket, request, status, body)
  socket.write(request)
  buffer = String.new(encoding: Encoding::BINARY)
  until buffer.include?("\r\n\r\n")
    raise "response timed out" unless socket.wait_readable(5.0)

    buffer.append_as_bytes(socket.readpartial(4096))
  end
  raise "wrong status" unless buffer.start_with?(status)

  start = buffer.byteindex("\r\n\r\n").to_i + 4
  while buffer.bytesize < start + body.bytesize
    raise "response timed out" unless socket.wait_readable(5.0)

    buffer.append_as_bytes(socket.readpartial(4096))
  end
  raise "wrong body" unless buffer.byteslice(start, buffer.bytesize - start) == body

  puts "verified #{body.bytesize} bytes"
end

server = Tana::Server.new(FileApp.new)
Tana::Server::HTTP1.enable(server)
port = server.listen_tcp("127.0.0.1", 0)
server.start
socket = TCPSocket.new("127.0.0.1", port)
data = File.binread(FileApp::PATH)
check(socket, "GET / HTTP/1.1\r\nHost: localhost\r\n\r\n", "HTTP/1.1 200 ", data)
check(socket, "GET /range HTTP/1.1\r\nHost: localhost\r\nRange: bytes=37-8228\r\n\r\n", "HTTP/1.1 206 ", data.byteslice(37, 8192))
check(socket, "GET /ping HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n", "HTTP/1.1 200 ", "ok")
socket.close
server.stop(1.0)
