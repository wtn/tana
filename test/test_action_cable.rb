require "test_helper"
require "tana/rack"
require "tana/testing/transport"

unless defined?(::ActiveSupport)
  module ::ActiveSupport
    def self.on_load(*)
      nil
    end
  end
end

unless defined?(::ActionCable::Connection::WebSocket)
  $LOADED_FEATURES << "action_cable.rb" unless $LOADED_FEATURES.include?("action_cable.rb")
  module ::ActionCable
    INTERNAL = { protocols: ["actioncable-v1-json"].freeze }.freeze
    module Connection
      class WebSocket
      end
    end
  end
end
require "tana/action_cable"

class TestActionCable < Minitest::Test
  include TanaTest

  def test_close_stops_alive_and_drops_messages_during_closing_handshake
    events = []
    target = Object.new
    target.define_singleton_method(:on_open) { events << :open }
    target.define_singleton_method(:on_message) { |m| events << [:msg, m] }
    target.define_singleton_method(:on_close) { |r, c| events << [:close, r, c] }
    target.define_singleton_method(:on_error) { |e| events << [:err, e] }

    msg = "AFTER_CLOSE"
    masked_frame = [0x81, 0x80 | msg.bytesize, 0, 0, 0, 0].pack("CCCCCC") + msg
    queue = Queue.new
    tr = Object.new
    tr.define_singleton_method(:read) { queue.pop }
    tr.define_singleton_method(:wait) { |_| 1 }
    tr.define_singleton_method(:wake) { nil }
    tr.define_singleton_method(:send_websocket) { |_| nil }
    tr.define_singleton_method(:send_some) { |b, o| b.bytesize - o }
    tr.define_singleton_method(:send_data) { |_, _| nil }
    tr.define_singleton_method(:reset) { |_| nil }
    tr.define_singleton_method(:cancelled?) { false }
    tr.define_singleton_method(:draining?) { false }
    tr.define_singleton_method(:deferred_send?) { false }

    block = Tana::HTTP2::HPACK::Block.new
    [[":method", "CONNECT"], [":protocol", "websocket"], [":scheme", "http"], [":authority", "x"], [":path", "/cable"], ["sec-websocket-version", "13"]].each do |k, v|
      block.add_strings(k, v)
    end
    req = Tana::Request.new(Tana::Fields.new(block), Tana::Body.new(tr, 0))
    res = Tana::Response.new(tr, false)
    env = { "rack.protocol" => ["websocket"], "tana.websocket" => Tana::Rack::Acceptor.new(req, res) }
    sock = Tana::ActionCable::Socket.new(env, target, ["actioncable-v1-json"])
    _, _, body = sock.rack_response
    runner = Thread.new { body.call(res.websocket) }
    wait_until { events.include?(:open) }

    sock.close
    alive_after_close = sock.alive?
    queue << masked_frame
    sleep(0.05)
    queue << nil
    runner.join(1.0)

    refute alive_after_close, "ActionCable::Socket#alive? remained true after close"
    refute_includes events, [:msg, "AFTER_CLOSE"], "revoked ActionCable socket executed message after close"
  end
end
