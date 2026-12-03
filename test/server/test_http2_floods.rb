require "test_helper"
require "objspace"
require "socket"
require "tmpdir"
require "tana/client"
require "tana/server"
require "tana/server/reactor"

# HTTP/2 floods over a socket against both servers. Each flood ends in
# a GOAWAY with the code of the limit and a close within the linger
# time, within bounds on the bytes the server writes, on CPU time and
# on retained memory, and the server answers a new connection afterwards.
class TestHTTP2Floods < Minitest::Test
  include TanaTest

  Frame = Tana::HTTP2::Frame
  HPACK = Tana::HTTP2::HPACK
  GET = [[":method", "GET"], [":scheme", "http"], [":authority", "x"], [":path", "/"]].freeze
  BIG = ("b" * 1_048_576).freeze
  CPU_SECONDS = 2.0
  CLOSE_SECONDS = 3.0
  MEMORY_BYTES = 16 * 1_048_576

  def wire(type, flags, stream_id, payload)
    out = "".b
    Frame.write_header(out, payload.bytesize, type, flags, stream_id)
    out << payload
  end

  def block(pairs, encoder = HPACK::Encoder.new)
    out = "".b
    encoder.start(out)
    pairs.each { |name, value| encoder.field(out, name, value) }
    out
  end

  def app
    lambda do |request, response|
      request.path == "/big" ? response.deliver(BIG) : response.deliver("ok")
    end
  end

  def memory
    GC.start
    ObjectSpace.memsize_of_all
  end

  # The frames in bytes as [type, flags, stream id, payload].
  def frames(bytes)
    out = []
    position = 0
    while (size = Frame.size(bytes, position, Frame::MAX_FRAME_SIZE)) > 0
      out << [Frame.type(bytes, position), Frame.flags(bytes, position), Frame.stream_id(bytes, position), bytes.byteslice(position + 9, size - 9)]
      position += size
    end
    out
  end

  # Starts the server of each class, sends the preface and the SETTINGS
  # exchange, and yields the socket. The block returns the count of
  # bytes it wrote. The verifier gets [frames from the server, bytes
  # written, whether the server closed] after the checks of each flood.
  def flood(settings = "", closes: true)
    [Tana::Server, Tana::Server::Reactor].each do |klass|
      config = Tana::Server::Config.new
      config.goaway_delay = 0.0
      config.drain_timeout = 1.0
      config.write_timeout = 0.5
      config.max_threads = 4
      config.error_handler = ->(_error, _context) {}
      yield_config(config)
      server = klass.new(app, config)
      Dir.mktmpdir do |dir|
        path = File.join(dir, "h2.sock")
        server.listen_unix(path)
        server.start
        begin
          warm(path)
          before = memory
          started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
          cpu = Process.clock_gettime(Process::CLOCK_PROCESS_CPUTIME_ID)
          socket = UNIXSocket.new(path)
          received = "".b
          closed = false
          reader = Thread.new do
            loop { received << socket.readpartial(65_536) }
          rescue EOFError, SystemCallError, IOError
            closed = true
          end
          socket.write(Frame::PREFACE + wire(Frame::SETTINGS, 0, 0, settings) + wire(Frame::SETTINGS, Frame::FLAG_ACK, 0, ""))
          written = yield(socket, klass)
          reader.join(closes ? 5 : 1.5)
          elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
          spent = Process.clock_gettime(Process::CLOCK_PROCESS_CPUTIME_ID) - cpu
          grown = memory - before
          result = [frames(received), written, closed]

          assert_equal closes, closed, "#{klass}: the server #{closes ? "kept the connection" : "closed"}"
          assert_operator elapsed, :<, CLOSE_SECONDS, "#{klass}: seconds to the close" if closes
          assert_operator spent, :<, CPU_SECONDS, "#{klass}: CPU seconds"
          assert_operator grown, :<, MEMORY_BYTES, "#{klass}: retained bytes"
          assert_operator received.bytesize, :<, 262_144, "#{klass}: bytes from the server"
          yield_result(result, klass)
          socket.close
          reader.kill
          warm(path)
        ensure
          server.stop(1.0)
        end
      end
    end
  end

  def yield_config(config)
    @configure&.call(config)
  end

  def yield_result(result, klass)
    @verify.call(result, klass)
  end

  # One request on a new connection.
  def warm(path)
    client = Tana::Client.unix(path, timeout: 5)
    client.start
    assert_equal 200, client.request("GET", "/").status
  ensure
    client&.close
  end

  # Writes until count frames went out or the server closed.
  def write_all(socket, frame, count, batch = 64)
    written = 0
    chunk = frame * batch
    (count / batch).times do
      socket.write(chunk)
      written += chunk.bytesize
    end
    written
  rescue SystemCallError, IOError
    written
  end

  def goaway(frames)
    frame = frames.reverse.find { |type, _, _, _| type == Frame::GOAWAY }
    frame && frame[3].unpack("NN")[1]
  end

  def assert_calm(result, klass)
    assert_equal Frame::ENHANCE_YOUR_CALM, goaway(result[0]), "#{klass}: GOAWAY code"
  end

  # CONTINUATION frames with no END_HEADERS (CVE-2024-27316 and the
  # others of the 2024 class): empty frames, and frames of one byte.
  def test_continuation_flood
    ["", "\0"].each do |fragment|
      @verify = ->(result, klass) { assert_calm(result, klass) }
      flood do |socket|
        socket.write(wire(Frame::HEADERS, Frame::FLAG_END_STREAM, 1, block(GET)))
        write_all(socket, wire(Frame::CONTINUATION, 0, 1, fragment), 1_000_000)
      end
    end
  end

  # A field block of full CONTINUATION frames ends at the block limit.
  def test_continuation_flood_of_large_frames
    @verify = ->(result, klass) { assert_calm(result, klass) }
    flood do |socket|
      socket.write(wire(Frame::HEADERS, Frame::FLAG_END_STREAM, 1, block(GET)))
      write_all(socket, wire(Frame::CONTINUATION, 0, 1, "\0" * 16_384), 4096, 4)
    end
  end

  # SETTINGS frames while the client reads no acknowledgement until the end.
  def test_settings_flood
    @verify = lambda do |result, klass|
      assert_calm(result, klass)
      assert_operator result[0].count { |type, flags, _, _| type == Frame::SETTINGS && flags == Frame::FLAG_ACK }, :<=, 101, klass.to_s
    end
    flood { |socket| write_all(socket, wire(Frame::SETTINGS, 0, 0, [Frame::SETTINGS_INITIAL_WINDOW_SIZE, 65_535].pack("nN")), 1_000_000) }
  end

  def test_ping_flood
    @verify = lambda do |result, klass|
      assert_calm(result, klass)
      assert_operator result[0].count { |type, _, _, _| type == Frame::PING }, :<=, 100, klass.to_s
    end
    flood { |socket| write_all(socket, wire(Frame::PING, 0, 0, "12345678"), 1_000_000) }
  end

  # Empty DATA frames on an open request (CVE-2019-9518).
  def test_empty_data_flood
    @verify = ->(result, klass) { assert_calm(result, klass) }
    flood do |socket|
      socket.write(wire(Frame::HEADERS, Frame::FLAG_END_HEADERS, 1, block(GET.map { |name, value| name == ":method" ? [name, "POST"] : [name, value] })))
      write_all(socket, wire(Frame::DATA, 0, 1, ""), 1_000_000)
    end
  end

  # WINDOW_UPDATE frames of one byte.
  def test_window_update_flood
    @verify = ->(result, klass) { assert_calm(result, klass) }
    flood { |socket| write_all(socket, wire(Frame::WINDOW_UPDATE, 0, 0, [1].pack("N")), 1_000_000) }
  end

  # One table entry of 3000 bytes, then header blocks of references to
  # the entry: 4000 bytes on the wire for a list of 12 MB each.
  def test_hpack_reference_bomb
    @verify = lambda do |result, klass|
      list, = result

      assert_equal Frame::ENHANCE_YOUR_CALM, goaway(list), "#{klass}: GOAWAY code"
      assert_operator list.count { |type, _, _, _| type == Frame::HEADERS }, :<=, 102, klass.to_s
    end
    flood do |socket|
      encoder = HPACK::Encoder.new
      socket.write(wire(Frame::HEADERS, 5, 1, block(GET + [["x-big", "v" * 3000]], encoder)))
      written = 0
      begin
        2000.times do |index|
          frame = wire(Frame::HEADERS, 5, 3 + (index * 2), block(GET, encoder) + ("\xbe".b * 4000))
          socket.write(frame)
          written += frame.bytesize
        end
      rescue SystemCallError, IOError
        nil
      end
      written
    end
  end

  # A dynamic table size update above SETTINGS_HEADER_TABLE_SIZE.
  def test_hpack_table_size_above_the_limit
    @verify = lambda do |result, klass|
      assert_equal Frame::COMPRESSION_ERROR, goaway(result[0]), "#{klass}: GOAWAY code"
    end
    flood do |socket|
      frame = wire(Frame::HEADERS, 5, 1, "\x3f\xe1\xff\x03".b + block(GET))
      socket.write(frame)
      frame.bytesize
    end
  end

  # Table size updates between 0 and the limit with a large insert each
  # time, which evicts and refills the table.
  def test_hpack_table_churn
    @verify = lambda do |result, klass|
      list, = result

      assert_equal Frame::ENHANCE_YOUR_CALM, goaway(list), "#{klass}: GOAWAY code"
    end
    flood do |socket|
      insert = "\x20\x3f\xe1\x1f\x40\x01a".b + [0x7f, 0xa1, 0x1e].pack("C*") + ("v" * 4000)
      written = 0
      begin
        20_000.times do |index|
          frame = wire(Frame::HEADERS, 5, 1 + (index * 2), insert)
          socket.write(frame)
          written += frame.bytesize
        end
      rescue SystemCallError, IOError
        nil
      end
      written
    end
  end

  # PRIORITY frames and frames of an unknown type are dropped (RFC 9113
  # 5.3 and 4.1): no state, no answer, and the connection stays open.
  def test_ignored_frames_stay_cheap
    @verify = lambda do |result, klass|
      list, = result

      assert_nil goaway(list), klass.to_s
      assert_equal 1, list.count { |type, _, stream_id, _| type == Frame::HEADERS && stream_id == 1 }, klass.to_s
    end
    flood(closes: false) do |socket|
      written = write_all(socket, wire(Frame::PRIORITY, 0, 3, [1, 16].pack("NC")), 100_000)
      written += write_all(socket, wire(0x4a, 0xff, 5, "unknown"), 100_000)
      socket.write(wire(Frame::HEADERS, 5, 1, block(GET)))
      written
    end
  end

  # A window of zero, and each allowed stream asks for 1 MB. Nothing
  # opens the windows. The server gives up each response after the
  # write timeout, and the threads come back.
  def test_zero_window_on_each_stream
    @configure = ->(config) { config.max_concurrent_streams = 16 }
    @verify = lambda do |result, klass|
      list, = result
      ended = list.count { |type, _, _, _| type == Frame::RST_STREAM } + (goaway(list) ? 16 : 0)

      assert_operator ended, :>=, 16, "#{klass}: #{list.map(&:first).tally}"
      assert_equal 0, list.count { |type, _, _, payload| type == Frame::DATA && !payload.empty? }, klass.to_s
    end
    flood([Frame::SETTINGS_INITIAL_WINDOW_SIZE, 0].pack("nN"), closes: false) do |socket|
      encoder = HPACK::Encoder.new
      path = GET.map { |name, value| name == ":path" ? [name, "/big"] : [name, value] }
      16.times { |index| socket.write(wire(Frame::HEADERS, 5, 1 + (index * 2), block(path, encoder))) }
      0
    end
  end
end
