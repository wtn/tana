# Measures Tana::WebSocket.mask: megabytes per second for payloads of
# 125 bytes, 16 KB and 1 MiB.
#
#   ruby -Ilib bench/mask.rb
#   RUBYOPT=--yjit ruby -Ilib bench/mask.rb
#
# Compiles with Spinel: spinel -I lib bench/mask.rb -o tmp/spinel/mask

require "tana/websocket"

def run(length, megabytes)
  payload = ("x" * length).b
  key = "\x37\xfa\x21\x3d".b
  rounds = (megabytes * 1_048_576) / length
  rounds = 1 if rounds < 1
  # Warm-up.
  i = 0
  while i < rounds / 4 + 1
    Tana::WebSocket.mask(payload, 0, length, key, 0)
    i += 1
  end
  start = Process.clock_gettime(Process::CLOCK_MONOTONIC)
  i = 0
  while i < rounds
    Tana::WebSocket.mask(payload, 0, length, key, 0)
    i += 1
  end
  seconds = Process.clock_gettime(Process::CLOCK_MONOTONIC) - start
  rate = (rounds * length) / (seconds * 1_048_576.0)
  puts "#{length} bytes: #{rate.round(1)} MB per second (#{rounds} rounds, #{(seconds * 1000).round(1)} ms)"
end

run(125, 64)
run(16_384, 128)
run(1_048_576, 128)
