require "support/connection_helper"

# The rate limits against the frames that HAProxy, Caddy and nginx send
# for ordinary traffic on a connection that many users share.
class TestProxyLimits < Minitest::Test
  include ConnectionTest

  def answer(peer, id, size)
    peer.connection.send_head(id, 200, fields([]), false)
    peer.connection.send_data(id, "x" * size, 0, size, true)
    peer.drain
  end

  def test_small_window_updates_that_answer_data_are_not_counted
    peer = started(window_update_limit: 5)
    50.times do |i|
      id = (i * 2) + 1
      peer.headers(id, POST, end_stream: false)
      peer.connection.send_head(id, 200, fields([]), false)
      peer.connection.send_data(id, "x" * 200, 0, 200, false)
      peer.window_update(id, 200)
      peer.window_update(0, 200)
      peer.rst_stream(id, Frame::CANCEL)
    end
    refute peer.connection.closed?
  end

  def test_small_window_updates_without_data_are_counted
    peer = started(window_update_limit: 5)
    6.times { peer.window_update(0, 1) }
    assert_equal "LIMIT-WINDOW-UPDATES", peer.events.last[3]
  end

  def test_small_window_updates_for_blocked_streams_are_counted
    peer = started({ Frame::SETTINGS_INITIAL_WINDOW_SIZE => 0 }, window_update_limit: 5)
    peer.headers(1, GET)
    peer.connection.send_head(1, 200, fields([]), false)
    sent = 0
    6.times do
      sent += peer.connection.send_data(1, "x" * 100, sent, 100 - sent, true)
      peer.window_update(1, 1)
    end
    assert_equal "LIMIT-WINDOW-UPDATES", peer.events.last[3]
  end

  def test_a_ping_with_each_reset_is_not_counted
    peer = started(ping_limit: 3)
    20.times do |i|
      peer.headers((i * 2) + 1, GET)
      peer.rst_stream((i * 2) + 1, Frame::CANCEL)
      peer.frame(Frame::PING, 0, 0, "12345678")
    end
    refute peer.connection.closed?
    4.times { peer.frame(Frame::PING, 0, 0, "12345678") }
    assert_equal "LIMIT-PINGS", peer.events.last[3]
  end

  def test_a_trusted_proxy_has_higher_limits
    [false, true].each do |trusted|
      peer = started(reset_limit: 5, trusted_proxy: trusted)
      20.times do |i|
        peer.headers((i * 2) + 1, GET)
        peer.rst_stream((i * 2) + 1, Frame::CANCEL)
        break if peer.connection.closed?
      end
      assert_equal !trusted, peer.connection.closed?
    end
    peer = started(reset_limit: 5, trusted_proxy: true)
    101.times do |i|
      peer.headers((i * 2) + 1, GET)
      peer.rst_stream((i * 2) + 1, Frame::CANCEL)
    end
    assert peer.connection.closed?
  end

  def test_rejections_have_the_limit_of_resets
    peer = started(refusal_limit: 2, reset_limit: 10)
    10.times { refute peer.connection.record_rejection(peer.now) }
    assert peer.connection.record_rejection(peer.now)
    assert peer.connection.closed?
  end

  def unacknowledged
    peer = Peer.new(settings_timeout: 10.0)
    peer.connection.start(peer.now)
    peer.feed(Frame::PREFACE + peer.frame_bytes(Frame::SETTINGS, 0, 0, ""))
    peer
  end

  def test_settings_deadline_waits_for_open_streams
    peer = unacknowledged
    peer.headers(1, GET)
    peer.tick(113.0)
    refute peer.connection.closed?
    answer(peer, 1, 10)
    peer.tick(114.0)
    refute peer.connection.closed?, "the late acknowledgement had no time to arrive"
    peer.tick(124.5)
    peer.tick(135.0)
    assert peer.connection.closed?
    assert_equal Frame::SETTINGS_TIMEOUT, peer.goaway[1]
  end

  def test_settings_deadline_without_streams
    peer = unacknowledged
    peer.tick(110.0)
    assert peer.connection.closed?
  end

  def test_the_end_of_an_upload_that_was_reset_is_not_counted
    peer = started(refusal_limit: 2)
    10.times do |i|
      id = (i * 2) + 1
      peer.headers(id, POST, end_stream: false)
      peer.data(id, "abc")
      peer.connection.reset(id, Frame::NO_ERROR)
      i.even? ? peer.data(id, "", end_stream: true) : peer.headers(id, [["x-sum", "1"]])
    end
    refute peer.connection.closed?
    3.times { peer.data(1, "", end_stream: true) }
    assert peer.connection.closed?, "frames after the end of a reset stream were not counted"
  end

  def test_uploads_after_the_final_goaway_keep_their_window
    peer = started(refusal_limit: 2)
    peer.headers(1, GET)
    peer.connection.goaway_final
    peer.headers(3, POST, end_stream: false)
    10.times { peer.data(3, "x" * 2000) }
    refute peer.connection.closed?
    answer(peer, 1, 10)
    assert_includes peer.sent(Frame::DATA).map { |_, id, _| id }, 1
  end
end
