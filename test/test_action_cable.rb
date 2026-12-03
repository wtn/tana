require "test_helper"
require "open3"
require "tmpdir"
require "tana/rack"
require "tana/testing/transport"

unless defined?(::ActiveSupport)
  module ::ActiveSupport
    def self.on_load(*, &_)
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
unless defined?(::ActionCable::VERSION::STRING)
  module ::ActionCable
    module VERSION
      STRING = "8.2.0.test"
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

  def build_websocket_class(methods = Tana::ActionCable::INTERFACE)
    Class.new do
      methods.each { |name| define_method(name) { nil } }
    end
  end

  def build_socket_holder(private_reader: true, public_reader: false)
    Class.new do
      attr_reader :websocket if private_reader || public_reader
      private :websocket if private_reader
    end
  end

  def test_check_accepts_complete_interface_for_both_rails_layouts
    # Rails 7.2 to 8.1 layout: Connection::Base and Connection::WebSocket.
    base_81 = build_socket_holder
    container_81 = Module.new
    container_81.const_set(:WebSocket, build_websocket_class)
    assert_nil Tana::ActionCable.check!(base_81, container_81)

    # Rails 8.2 layout: Server::Socket and Server::Socket::WebSocket.
    socket_82 = build_socket_holder
    socket_82.const_set(:WebSocket, build_websocket_class)
    assert_nil Tana::ActionCable.check!(socket_82, socket_82)
  end

  def test_check_raises_load_error_when_websocket_method_is_missing
    base = build_socket_holder
    container = Module.new
    container.const_set(:WebSocket, build_websocket_class(Tana::ActionCable::INTERFACE - [:transmit]))

    error = assert_raises(LoadError) { Tana::ActionCable.check!(base, container) }
    assert_includes error.message, ::ActionCable::VERSION::STRING
    assert_includes error.message, "transmit"
    assert_includes error.message, "Rails 7.2 to 8.2"
  end

  def test_check_raises_load_error_when_websocket_wrapper_class_is_missing
    base = build_socket_holder
    empty_container = Module.new

    error = assert_raises(LoadError) { Tana::ActionCable.check!(base, empty_container) }
    assert_includes error.message, ::ActionCable::VERSION::STRING
    assert_includes error.message, "WebSocket is missing"
    assert_includes error.message, "Rails 7.2 to 8.2"
  end

  def test_check_raises_load_error_when_autoload_does_not_define_websocket
    Dir.mktmpdir do |dir|
      path = File.join(dir, "web_socket.rb")
      File.write(path, "")
      container = Module.new
      container.autoload(:WebSocket, path)

      error = assert_raises(LoadError) do
        capture_io { Tana::ActionCable.check!(build_socket_holder, container) }
      end
      assert_includes error.message, ::ActionCable::VERSION::STRING
      assert_includes error.message, "WebSocket is missing"
    end
  end

  def test_check_preserves_unrelated_autoload_errors
    Dir.mktmpdir do |dir|
      path = File.join(dir, "web_socket.rb")
      File.write(path, "MissingCableDependency.new")
      container = Module.new
      container.autoload(:WebSocket, path)

      error = assert_raises(NameError) { Tana::ActionCable.check!(build_socket_holder, container) }
      assert_equal :MissingCableDependency, error.name
    end
  end

  def test_check_raises_load_error_when_private_websocket_reader_is_missing
    container = Module.new
    container.const_set(:WebSocket, build_websocket_class)

    missing_reader = build_socket_holder(private_reader: false)
    error = assert_raises(LoadError) { Tana::ActionCable.check!(missing_reader, container) }
    assert_includes error.message, "private websocket reader"

    public_reader = build_socket_holder(private_reader: false, public_reader: true)
    error = assert_raises(LoadError) { Tana::ActionCable.check!(public_reader, container) }
    assert_includes error.message, "private websocket reader"
  end

  def test_connection_replaces_websocket_only_when_tana_websocket_present
    holder = Class.new do
      attr_reader :websocket

      def initialize(_server, _env, coder: :json)
        @coder = coder
        @websocket = :default_socket
      end
    end
    holder.prepend(Tana::ActionCable::Connection)

    plain = holder.new(:server, {})
    assert_equal :default_socket, plain.websocket

    tr = Tana::Testing::Transport.new
    block = Tana::HTTP2::HPACK::Block.new
    [[":method", "CONNECT"], [":protocol", "websocket"], [":scheme", "http"], [":authority", "x"], [":path", "/cable"]].each do |k, v|
      block.add_strings(k, v)
    end
    req = Tana::Request.new(Tana::Fields.new(block), Tana::Body.new(tr, 0))
    res = Tana::Response.new(tr, false)
    tana = holder.new(:server, { "tana.websocket" => Tana::Rack::Acceptor.new(req, res) })
    assert_instance_of Tana::ActionCable::Socket, tana.websocket
  end

  def test_load_prepends_server_socket_immediately_on_8_2_and_uses_hook_otherwise
    lib = File.expand_path("../lib", __dir__)

    script_82 = <<~RUBY
      $LOADED_FEATURES << "action_cable.rb"
      module ActiveSupport
        def self.on_load(*)
          raise "should not register :action_cable_connection on 8.2"
        end
      end
      module ActionCable
        module VERSION; STRING = "8.2.0.alpha"; end
        INTERNAL = { protocols: ["actioncable-v1-json"].freeze }.freeze
        module Connection
          class Base
            def initialize(_server, _socket); end
          end
        end
        module Server
          class Socket
            class WebSocket
              %i[possible? alive? transmit close protocol rack_response].each { |m| define_method(m) { nil } }
            end
            def initialize(_server, _env, coder: nil)
              @websocket = :native
            end
            private
            attr_reader :websocket
          end
        end
      end
      require "tana/action_cable"
      raise "Server::Socket not prepended" unless ActionCable::Server::Socket.ancestors.first == Tana::ActionCable::Connection
      raise "Connection::Base should not be prepended" if ActionCable::Connection::Base.ancestors.include?(Tana::ActionCable::Connection)
      print "ok"
    RUBY
    out, status = Open3.capture2e(RbConfig.ruby, "-I", lib, "-e", script_82)
    assert_predicate status, :success?, out
    assert_equal "ok", out

    script_81 = <<~RUBY
      $LOADED_FEATURES << "action_cable.rb"
      module ActiveSupport
        HOOKS = {}
        def self.on_load(name, &block)
          HOOKS[name] = block
        end
      end
      module ActionCable
        module VERSION; STRING = "8.1.4.1"; end
        INTERNAL = { protocols: ["actioncable-v1-json"].freeze }.freeze
        module Connection
          class WebSocket
            %i[possible? alive? transmit close protocol rack_response].each { |m| define_method(m) { nil } }
          end
          class Base
            def initialize(_server, _env, coder: nil)
              @websocket = :native
            end
            private
            attr_reader :websocket
          end
        end
      end
      require "tana/action_cable"
      raise "prepended before on_load" if ActionCable::Connection::Base.ancestors.include?(Tana::ActionCable::Connection)
      ActionCable::Connection::Base.class_eval(&ActiveSupport::HOOKS.fetch(:action_cable_connection))
      raise "Connection::Base not prepended" unless ActionCable::Connection::Base.ancestors.first == Tana::ActionCable::Connection
      print "ok"
    RUBY
    out, status = Open3.capture2e(RbConfig.ruby, "-I", lib, "-e", script_81)
    assert_predicate status, :success?, out
    assert_equal "ok", out
  end
end
