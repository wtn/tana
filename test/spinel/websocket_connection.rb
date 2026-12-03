# Driver for the Spinel build of Tana::WebSocket::Connection over a
# transport in memory, with and without permessage-deflate. The output
# under Spinel is compared with the output under CRuby (rake spinel).

require "tana/body"
require "tana/fields"
require "tana/http2/hpack/block"
require "tana/request"
require "tana/response"
require "tana/transport"
require "tana/websocket"
require "tana/websocket/decoder"
require "tana/websocket/deflate"

# Supplies the chunks of the client and records what the server sent.
class TunnelTransport < Tana::Transport
  attr_reader :sent
  attr_reader :status
  attr_reader :ended

  def initialize(chunks, silent_at)
    @chunks = chunks
    @next = 0
    @silent_at = silent_at
    @sent = "".b
    @status = 0
    @ended = false
    @woken = false
    @window = 1_000_000
  end

  #: () -> String?
  def read
    return nil if @next >= @chunks.length

    chunk = @chunks[@next]
    @next += 1
    chunk
  end

  #: (Float) -> Integer
  def wait(seconds)
    if @woken
      @woken = false
      return 2
    end
    if @next == @silent_at
      @silent_at = -1
      return 0
    end
    1
  end

  def wake
    @woken = true
  end

  #: (String, Integer) -> Integer
  def send_some(bytes, offset)
    count = bytes.bytesize - offset
    count = @window if count > @window
    @window -= count
    @sent.append_as_bytes(bytes.byteslice(offset, count))
    count
  end

  def open_window(bytes)
    @window += bytes
  end

  def window_to(bytes)
    @window = bytes
  end

  def reset(code)
    puts "  reset #{code}"
    @ended = true
  end

  #: () -> Tana::Fields?
  def trailers
    nil
  end

  #: () -> bool
  def cancelled?
    false
  end

  def send_head(status, fields, end_stream)
    @status = status
    extensions = fields["sec-websocket-extensions"]
    protocol = fields["sec-websocket-protocol"]
    puts "  head #{status} protocol [#{protocol.nil? ? "-" : protocol}] extensions [#{extensions.nil? ? "-" : extensions}]"
  end

  def send_data(bytes, end_stream)
    @sent.append_as_bytes(bytes)
    @ended = end_stream
  end

  def send_response(status, fields, body)
    @status = status
  end

  def send_trailers(fields)
    @ended = true
  end
end

class Accepted
  def call(response)
    puts "  accepted #{response.status}"
  end
end

KEY = "\x37\xfa\x21\x3d".b

def frame(opcode, payload)
  Tana::WebSocket.append_masked("".b, opcode, payload, true, KEY)
end

def compressed(opcode, payload)
  bytes = frame(opcode, payload)
  bytes.setbyte(0, bytes.getbyte(0) | 0x40)
  bytes
end

def request_for(transport, extensions)
  block = Tana::HTTP2::HPACK::Block.new
  block.add_strings(":method", "CONNECT")
  block.add_strings(":scheme", "https")
  block.add_strings(":authority", "example.com")
  block.add_strings(":path", "/cable")
  block.add_strings(":protocol", "websocket")
  block.add_strings("sec-websocket-version", "13")
  block.add_strings("sec-websocket-protocol", "chat, superchat")
  block.add_strings("sec-websocket-extensions", extensions) unless extensions.empty?
  Tana::Request.new(Tana::Fields.new(block), Tana::Body.new(transport, -1))
end

def show_sent(transport, compression)
  decoder = Tana::WebSocket::Decoder.new(1_048_576, false)
  decoder.compression = compression
  decoder.feed(transport.sent)
  while true
    event = decoder.next_event
    break if event == Tana::WebSocket::Decoder::NONE

    if event == Tana::WebSocket::Decoder::CLOSE_FRAME
      puts "  sent close #{decoder.close_code} [#{decoder.payload}]"
    else
      puts "  sent event #{event} #{decoder.payload.bytesize} bytes compressed #{decoder.compressed}"
    end
  end
  puts "  stream ended #{transport.ended}"
end

def session(label, chunks, silent_at, extensions)
  puts "session #{label}"
  transport = TunnelTransport.new(chunks, silent_at)
  request = request_for(transport, extensions)
  response = Tana::Response.new(transport, false)
  response.on_finish(Accepted.new)
  extension = extensions.empty? ? nil : Tana::WebSocket::Deflate.negotiate(request["sec-websocket-extensions"])
  puts "  websocket #{request.websocket?} offered #{request.websocket_protocols.join("+")}"
  socket = response.accept_websocket(request, "chat", 1000, extension)
  while true
    message = socket.read
    break if message.nil?

    puts "  message #{message.bytesize} bytes text #{socket.text?} valid #{message.valid_encoding?}"
    if socket.text?
      (socket << ("echo " + message)).flush
    else
      socket.write_binary(message)
    end
  end
  error = socket.error
  puts "  closed #{socket.closed?} code #{socket.close_code} reason [#{socket.close_reason}] error [#{error.nil? ? "-" : error}]"
  show_sent(transport, !extensions.empty?)
end

# enqueue with a send window of `window` bytes and a bound of `bound`
# held bytes; the window opens before the first read when `opens`.
def queued(label, chunks, window, bound, opens)
  puts "queued #{label}"
  transport = TunnelTransport.new(chunks, -1)
  request = request_for(transport, "")
  response = Tana::Response.new(transport, false)
  response.on_finish(Accepted.new)
  socket = response.accept_websocket(request, "chat", 1000, nil)
  socket.max_pending_bytes = bound
  transport.window_to(window)
  puts "  enqueue #{socket.enqueue("first message " + ("x" * 30))} #{socket.enqueue("second " + ("y" * 30))} #{socket.enqueue_binary("\x00\xff".b)}"
  puts "  pending #{socket.pending_bytes}"
  transport.window_to(100_000) if opens
  while true
    message = socket.read
    break if message.nil?

    puts "  message #{message.bytesize} bytes"
    puts "  enqueue #{socket.enqueue("after " + message)}"
  end
  error = socket.error
  puts "  closed #{socket.closed?} code #{socket.close_code} error [#{error.nil? ? "-" : error}] enqueue #{socket.enqueue("late")}"
  show_sent(transport, false)
end

client = Tana::WebSocket::Deflate.negotiate("permessage-deflate")
hello = client.nil? ? "".b : client.deflate("Hello")
puts "deflate #{hello.bytesize} bytes, first #{hello.getbyte(0)}"

session("plain", [frame(Tana::WebSocket::TEXT, "café"), frame(Tana::WebSocket::PING, "p") + frame(Tana::WebSocket::BINARY, "\x00\xff".b),
                  frame(Tana::WebSocket::CLOSE, "\x03\xe8bye".b)], -1, "")
session("stream end", [frame(Tana::WebSocket::TEXT, "x")], -1, "")
session("no mask", [Tana::WebSocket.append("".b, Tana::WebSocket::TEXT, "x", true)], -1, "")
session("too long", [frame(Tana::WebSocket::BINARY, "x" * 1001)], -1, "")
session("silent peer", [frame(Tana::WebSocket::TEXT, "a"), frame(Tana::WebSocket::PONG, "") + frame(Tana::WebSocket::CLOSE, "")], 1, "")
session("deflate", [compressed(Tana::WebSocket::TEXT, hello), frame(Tana::WebSocket::TEXT, "long " * 100),
                    frame(Tana::WebSocket::CLOSE, "\x03\xe8".b)], -1, "permessage-deflate; client_max_window_bits")
session("truncated stored block", [compressed(Tana::WebSocket::BINARY, "\x00\x10\x00\xef\xffHELLO".b)], -1, "permessage-deflate")
session("final block", [
  compressed(Tana::WebSocket::TEXT, "\xf3\x48\xcd\xc9\xc9\x07\x00\x00".b),
  compressed(Tana::WebSocket::TEXT, hello),
  frame(Tana::WebSocket::CLOSE, "\x03\xe8".b),
], -1, "permessage-deflate")
session("deflate bomb", [compressed(Tana::WebSocket::BINARY, client.nil? ? "".b : client.deflate("\0" * 100_000))], -1, "permessage-deflate")
queued("window", [frame(Tana::WebSocket::PING, "p") + frame(Tana::WebSocket::TEXT, "x"), frame(Tana::WebSocket::CLOSE, "\x03\xe8".b)], 1000, 1000, false)
queued("held", [frame(Tana::WebSocket::PING, "p") + frame(Tana::WebSocket::TEXT, "x"), frame(Tana::WebSocket::CLOSE, "\x03\xe8".b)], 7, 1000, true)
queued("slow with no window", [frame(Tana::WebSocket::TEXT, "x")], 0, 50, false)
queued("slow with a partial frame", [frame(Tana::WebSocket::TEXT, "x")], 7, 50, true)
queued("slow with a close frame", [frame(Tana::WebSocket::TEXT, "x")], 0, 50, true)
