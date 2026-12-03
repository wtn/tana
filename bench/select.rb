# Measures how long IO.select takes to return on CRuby when one socket
# is readable at the call, while 3 threads run Ruby code, by the count
# of sockets in the call.
#
#   ruby bench/select.rb
#
# A call that returns in about 0 ms kept the GVL. A call that takes
# about 3 timeslices gave up the GVL and waited for the busy threads.

require "socket"

def now
  Process.clock_gettime(Process::CLOCK_MONOTONIC)
end

3.times { Thread.new { loop { 200_000.times { nil } } } }
reader, writer = UNIXSocket.pair
writer.write("x")
puts RUBY_DESCRIPTION
[0, 10, 30, 50, 200].each do |idle|
  pairs = Array.new(idle) { UNIXSocket.pair }
  ios = pairs.map(&:first) + [reader]
  sleep(0.3)
  started = now
  IO.select(ios)
  blocking = now - started
  sleep(0.3)
  started = now
  IO.select(ios, nil, nil, 0)
  polling = now - started
  puts format("%3d idle sockets and 1 readable: IO.select %7.2f ms, IO.select with timeout 0 %7.2f ms", idle, blocking * 1000, polling * 1000)
end
