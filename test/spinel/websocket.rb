# Driver for the Spinel build of the WebSocket frame codec. The output
# under Spinel is compared with the output under CRuby (rake spinel).

require "tana/websocket"
require "tana/websocket/decoder"

def hex(bytes)
  out = ""
  i = 0
  while i < bytes.bytesize && i < 24
    byte = bytes.getbyte(i)
    out = out + (byte < 16 ? "0" : "") + byte.to_s(16)
    i += 1
  end
  out
end

def frame(opcode, payload, fin)
  Tana::WebSocket.append_masked("".b, opcode, payload, fin, "\x37\xfa\x21\x3d".b)
end

def decode(label, bytes, chunk, limit, masked)
  decoder = Tana::WebSocket::Decoder.new(limit, masked)
  puts "decode #{label} in chunks of #{chunk}"
  begin
    position = 0
    while position < bytes.bytesize
      decoder.feed(bytes.byteslice(position, chunk))
      position += chunk
      while true
        event = decoder.next_event
        break if event == Tana::WebSocket::Decoder::NONE

        if event == Tana::WebSocket::Decoder::CLOSE_FRAME
          puts "  close #{decoder.close_code} [#{decoder.payload}]"
        else
          puts "  event #{event} #{decoder.payload.bytesize} bytes [#{hex(decoder.payload)}] valid #{decoder.payload.valid_encoding?}"
        end
      end
    end
  rescue Tana::Error => e
    puts "  #{e.rule}: #{e.message} (close #{Tana::WebSocket::Decoder.close_code_for(e.rule)})"
  end
end

puts "text #{hex(Tana::WebSocket.append("".b, Tana::WebSocket::TEXT, "Hello", true))}"
puts "masked #{hex(frame(Tana::WebSocket::TEXT, "Hello", true))}"
puts "medium #{hex(Tana::WebSocket.append("".b, Tana::WebSocket::BINARY, "x" * 256, true).byteslice(0, 4))}"
puts "long #{hex(Tana::WebSocket.append("".b, Tana::WebSocket::BINARY, "x" * 65_536, true).byteslice(0, 10))}"
puts "close #{hex(Tana::WebSocket.append_close("".b, 1002, "bad"))} #{hex(Tana::WebSocket.append_close("".b, 1005, "x"))}"
puts "close length #{Tana::WebSocket.append_close("".b, 1000, "r" * 200).bytesize}"
puts "codes #{Tana::WebSocket.close_code?(1000)} #{Tana::WebSocket.close_code?(1005)} #{Tana::WebSocket.close_code?(4999)} #{Tana::WebSocket.close_code?(5000)}"

messages = frame(Tana::WebSocket::TEXT, "café", true) + frame(Tana::WebSocket::BINARY, "\x00\xff\xfe".b, true) +
  frame(Tana::WebSocket::TEXT, "Hel", false) + frame(Tana::WebSocket::PING, "p", true) +
  frame(Tana::WebSocket::CONTINUATION, "lo", true) + frame(Tana::WebSocket::CLOSE, "\x03\xe8bye".b, true)
decode("messages", messages, 1000, 1_048_576, true)
decode("messages", messages, 1, 1_048_576, true)
decode("messages", messages, 5, 1_048_576, true)
decode("large", frame(Tana::WebSocket::BINARY, "y" * 70_000, true), 4099, 1_048_576, true)
decode("server frame", Tana::WebSocket.append("".b, Tana::WebSocket::TEXT, "Hello", true), 100, 1000, false)
decode("no mask", Tana::WebSocket.append("".b, Tana::WebSocket::TEXT, "x", true), 100, 1000, true)
decode("reserved bit", "\xc1\x80\x00\x00\x00\x00".b, 100, 1000, true)
decode("opcode", frame(3, "", true), 100, 1000, true)
decode("fragmented ping", frame(Tana::WebSocket::PING, "", false), 100, 1000, true)
decode("long ping", frame(Tana::WebSocket::PING, "x" * 126, true), 100, 1000, true)
decode("length", "\x82\xfe\x00\x7d".b, 100, 1000, true)
decode("continuation", frame(Tana::WebSocket::CONTINUATION, "x", true), 100, 1000, true)
decode("not utf-8", frame(Tana::WebSocket::TEXT, "\xff".b, true), 100, 1000, true)
decode("close code", frame(Tana::WebSocket::CLOSE, "\x03\xed".b, true), 100, 1000, true)
decode("too big", frame(Tana::WebSocket::BINARY, "x" * 11, true), 100, 10, true)
decode("invalid fragment", frame(Tana::WebSocket::TEXT, "\xed\xa0".b, false), 1, 1000, true)
decode("unfinished frame", frame(Tana::WebSocket::TEXT, "a\xf4\x90x".b, true).byteslice(0, 9), 1, 1000, true)
split = frame(Tana::WebSocket::TEXT, "\xf0\x90".b, false) + frame(Tana::WebSocket::CONTINUATION, "\x80\x80".b, true)
decode("split text", split, 1, 1000, true)
