require "action_cable"
require "tana/error"
require "tana/rack"

module Tana
  # Action Cable over Tana's WebSocket connection. Action Cable takes
  # the socket of a client with rack.hijack, unavailable on HTTP/2.
  # Loading this file replaces the socket object of an Action Cable
  # connection when the request came through Tana::Rack::Adapter:
  #
  #   # config/initializers/tana.rb
  #   require "tana/action_cable"
  #
  # The choices are in docs/policy/action_cable.md.
  module ActionCable
    # What Action Cable calls on its socket object
    # (ActionCable::Server::Socket::WebSocket or
    # ActionCable::Connection::WebSocket).
    INTERFACE = [:possible?, :alive?, :transmit, :close, :protocol, :rack_response].freeze

    class << self
      # The most bytes held for a client that does not read, before its
      # connection is closed as a slow consumer. nil for the value of
      # the server (Config#tunnel_max_pending_bytes).
      attr_accessor :max_pending_bytes
    end

    # The socket of one Action Cable connection: the six methods of
    # Action Cable's WebSocket wrapper over a
    # Tana::WebSocket::Connection.
    class Socket
      # event_target is the ActionCable::Server::Socket (Rails 8.2) or
      # ActionCable::Connection::Base (Rails 7.2 to 8.1), which takes
      # on_open, on_message, on_error and on_close.
      def initialize(env, event_target, protocols = ::ActionCable::INTERNAL[:protocols])
        @acceptor = env.fetch("tana.websocket")
        @event_target = event_target
        @protocol = @acceptor.protocols.find { |protocol| protocols.include?(protocol) }
        @connection = nil
      end

      def possible?
        true
      end

      def alive?
        connection = @connection
        !connection.nil? && !connection.closing?
      end

      # A String or a Numeric is sent as a text message, and an Array
      # of bytes as a binary message.
      def transmit(message)
        connection = @connection
        return false if connection.nil? || connection.closing?

        # enqueue does not wait for the client: a broadcast goes on to
        # the next connection.
        case message
        when Numeric then connection.enqueue(message.to_s)
        when String then connection.enqueue(message)
        when Array then connection.enqueue_binary(message.pack("C*"))
        else false
        end
      end

      # Called from a thread of Action Cable: sends the Close frame, and
      # the thread that reads the connection ends it.
      def close(code = nil, reason = nil)
        code ||= 1000
        unless code == 1000 || (code >= 3000 && code <= 4999)
          raise ArgumentError, "the close code must be 1000 or 3000 to 4999, and #{code} is neither"
        end

        @connection&.shutdown(code, reason || "")
      end

      attr_reader :protocol

      # Accepts the WebSocket. The body runs the connection on the
      # thread of the request.
      def rack_response
        @connection = @acceptor.accept(@protocol)
        bound = Tana::ActionCable.max_pending_bytes
        @connection.max_pending_bytes = bound if bound
        [200, {}, method(:run)]
      end

      private

      def run(_connection)
        connection = @connection
        @event_target.on_open
        while (message = connection.read)
          @event_target.on_message(message) if alive?
        end
      ensure
        error = connection&.error
        @event_target.on_error(error) if error
        @event_target.on_close(connection&.close_reason.to_s, connection&.close_code || 1006)
      end
    end

    # Prepended to ActionCable::Server::Socket (Rails 8.2) or
    # ActionCable::Connection::Base (Rails 7.2 to 8.1).
    module Connection
      def initialize(server, env, **options)
        super
        @websocket = Tana::ActionCable::Socket.new(env, self) if env.key?("tana.websocket")
      end
    end

    # Raises when Action Cable does not have the private interface this
    # file replaces.
    def self.check!(base, container)
      socket = begin
        container.const_get(:WebSocket, false)
      rescue NameError => error
        raise unless error.name == :WebSocket
      end
      missing = INTERFACE.reject { |name| socket.method_defined?(name) } if socket.is_a?(Module)
      detail = if missing.nil?
        "#{container}::WebSocket is missing"
      elsif !missing.empty?
        "#{socket} lacks #{missing.join(", ")}"
      elsif !base.private_method_defined?(:websocket)
        "#{base} has no private websocket reader"
      else
        return
      end
      raise LoadError, "tana/action_cable does not fit Action Cable #{::ActionCable::VERSION::STRING}: " \
                       "#{detail}. The adapter is written for Rails 7.2 to 8.2."
    end

    if defined?(::ActionCable::Server::Socket)
      check!(::ActionCable::Server::Socket, ::ActionCable::Server::Socket)
      ::ActionCable::Server::Socket.prepend(Connection)
    else
      ::ActiveSupport.on_load(:action_cable_connection) do
        Tana::ActionCable.check!(self, ::ActionCable::Connection)
        prepend Tana::ActionCable::Connection
      end
    end
  end
end
