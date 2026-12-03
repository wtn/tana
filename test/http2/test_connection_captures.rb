require "support/connection_helper"

# The frames of the capture files through Tana::HTTP2::Connection, and the
# same frames with bytes changed.
class TestConnectionCaptures < Minitest::Test
  include ConnectionTest

  # The bytes of each connection in a capture file, with zeros for the
  # DATA payloads the file leaves out. The WINDOW_UPDATE frames are left
  # out: each one answers response bytes of the capture server, which
  # the replay sends at other moments.
  def connections(name)
    list = []
    File.foreach(File.join(CAPTURES, "#{name}.txt"), chomp: true) do |line|
      if line.start_with?("# connection ")
        list << Frame::PREFACE.dup
      elsif !line.start_with?("#") && !line.empty?
        header, payload = line.split
        next if header[6, 2] == "08"

        list.last << [header].pack("H*")
        list.last << (payload.start_with?("*") ? "\0" * Integer(payload.delete_prefix("*")) : [payload].pack("H*")) if payload
      end
    end
    list
  end

  def names
    Dir.glob(File.join(CAPTURES, "*.txt")).map { |path| File.basename(path, ".txt") }.sort
  end

  def run_connection(bytes, step)
    peer = Peer.new(initial_window_size: 16_777_216, connection_window_size: 67_108_864)
    peer.connection.start(peer.now)
    position = 0
    while position < bytes.bytesize
      peer.connection.receive(bytes.byteslice(position, step), peer.now)
      position += step
      while (code = peer.connection.next_event) != Connection::EVENT_NONE
        id = peer.connection.event_stream_id
        peer.events << [EVENT_NAMES[code], id, peer.connection.event_error_code, peer.connection.event_rule]
        stream = peer.connection.stream(id)
        if code == Connection::EVENT_DATA && stream
          peer.connection.consume(id, peer.connection.take_body(stream).bytesize)
        elsif code == Connection::EVENT_END_STREAM && stream
          peer.connection.send_head(id, 200, fields([["content-length", "2"]]), false)
          peer.connection.send_data(id, "ok", 0, 2, true)
        end
      end
      peer.connection.take_output
    end
    peer
  end

  def test_each_capture_runs_without_a_connection_error
    counts = {}
    names.each do |name|
      tally = Hash.new(0)
      connections(name).each do |bytes|
        peer = run_connection(bytes, 4096)

        refute peer.connection.closed?, name
        assert_equal 0, peer.connection.stream_count, name unless name == "haproxy-plain"
        peer.events.each { |event| tally[event[0]] += 1 unless event[0] == :data || event[0] == :window }
      end
      counts[name] = tally
    end

    assert_equal({ headers: 5, end_stream: 5 }, counts["curl-plain"])
    assert_equal({ headers: 11, end_stream: 11 }, counts["haproxy-plain"])
    assert_equal({ headers: 10, end_stream: 10 }, counts["nginx-plain"])
    assert_equal({ headers: 10, end_stream: 10 }, counts["nginx-table-size-0"])
    assert_equal({ headers: 16, end_stream: 16 }, counts["nginx-upload"])
    assert_equal({ headers: 8, end_stream: 8 }, counts["haproxy-upload"])
    assert_equal({ headers: 4, end_stream: 4 }, counts["haproxy-cookies"])
    assert_equal({ headers: 3, end_stream: 3, refused: 4 }, counts["curl-repeat"])
    assert_equal({ headers: 13, end_stream: 13, refused: 4 }, counts["haproxy-repeat"])
    assert_equal({ headers: 9, end_stream: 9, refused: 3 }, counts["nginx-repeat"])
    counts.each do |name, tally|
      assert_empty tally.keys - [:headers, :end_stream, :refused], name
      assert_equal tally[:headers], tally[:end_stream], name
    end
  end

  def test_the_events_do_not_depend_on_how_the_bytes_are_split
    ["curl-cookies", "haproxy-plain", "nginx-repeat"].each do |name|
      connections(name).each do |bytes|
        whole = run_connection(bytes, bytes.bytesize).events.reject { |event| event[0] == :data }

        [1, 7, 100].each do |step|
          assert_equal whole, run_connection(bytes, step).events.reject { |event| event[0] == :data }, name
        end
      end
    end
  end

  # No input raises out of receive, and a connection error leaves one
  # GOAWAY at the end of the output.
  def test_changed_bytes
    random = Random.new(20_261_203)
    sources = ["curl-plain", "haproxy-plain", "nginx-plain", "curl-cookies", "haproxy-repeat"].flat_map { |name| connections(name) }
    closes = Hash.new(0)
    1500.times do
      bytes = sources[random.rand(sources.length)].dup
      (1 + random.rand(3)).times do
        position = 24 + random.rand(bytes.bytesize - 24)
        case random.rand(3)
        when 0 then bytes.setbyte(position, random.rand(256))
        when 1 then bytes.bytesplice(position, 1 + random.rand(3), "")
        else bytes.bytesplice(position, 0, random.bytes(1 + random.rand(3)))
        end
      end
      peer = Peer.new
      peer.connection.start(peer.now)
      peer.feed(bytes)
      peer.events.each do |event|
        next unless event[0] == :headers && peer.connection.stream(event[1])

        peer.connection.send_head(event[1], 200, fields([]), true)
      end
      peer.drain
      close = peer.events.find { |event| event[0] == :close }
      closes[close ? close[3] : "open"] += 1

      assert_equal !close.nil?, peer.connection.closed?
      assert_equal close ? 1 : 0, peer.sent(Frame::GOAWAY).length
      assert_equal Frame::GOAWAY, peer.frames.last[0] if close && peer.frames.last[0] != Frame::RST_STREAM
    end

    assert_operator closes.length, :>=, 8, closes.inspect
  end
end
