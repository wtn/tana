require "support/captures_helper"
require "support/connection_helper"

class TestUploadWindows < Minitest::Test
  include ConnectionTest
  include CapturesTest

  def test_proxy_uploads
    %w[nginx haproxy].each do |proxy|
      requests = replay("#{proxy}-upload").requests
      assert_equal (proxy == "nginx" ? 16 : 8), requests.size
      requests.each do |request|
        peer = started
        peer.headers(1, POST, end_stream: false)
        expected = []
        stream = connection = 0
        request.chunks.each_with_index do |length, i|
          last = i == request.chunks.size - 1
          peer.data(1, "x" * length, end_stream: last)
          peer.connection.consume(1, length)
          peer.drain
          stream += length
          connection += length
          if stream >= 131_072 && !last
            expected << [1, stream]
            stream = 0
          end
          if connection >= 524_288
            expected << [0, connection]
            connection = 0
          end
        end
        assert_equal request.data_length, peer.connection.take_body(peer.connection.stream(1)).bytesize
        assert_equal expected, peer.sent(Frame::WINDOW_UPDATE).map { |_, id, payload| [id, payload.unpack1("N")] }
        assert_empty peer.resets
      end
    end
  end

  def test_cancel_returns_credit_to_the_other_upload
    peer = started(initial_window_size: 65_536, connection_window_size: 65_536)
    [1, 3].each { |id| peer.headers(id, POST, end_stream: false) }
    2.times { peer.data(1, "a" * 16_384) }
    2.times { peer.data(3, "b" * 16_384) }
    peer.rst_stream(1, Frame::CANCEL)
    assert_equal [[0, 0, [32_768].pack("N")]], peer.sent(Frame::WINDOW_UPDATE)
    peer.data(3, "c" * 16_384, end_stream: true)
    assert_equal ("b" * 32_768) + ("c" * 16_384), peer.connection.take_body(peer.connection.stream(3))
    peer.connection.consume(3, 49_152)
    peer.headers(5, GET)
    assert_includes peer.event_names, [:end_stream, 5]
    assert_empty peer.resets
  end
end
