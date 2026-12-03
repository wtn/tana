require "tana/server/networks"
require "openssl"
require "socket"
require "tana/request"
require "tana/server/listener"
require "tana/server/proxy_v2"
require "tana/server/tls/socket"

module Tana
  class Server
    module TLS
      # A client certificate is verified only during the handshake.
      class Connections
        def initialize(context)
          @context = context
          @mutex = Mutex.new
          @sockets = {}
        end

        def add(socket, context)
          @mutex.synchronize do
            unless @context.equal?(context)
              return false if TLS.client_auth_required?(@context) || TLS.client_auth_required?(context)
            end

            socket.registry = self
            @sockets[socket] = true
          end
          true
        end

        #: (Socket) -> void
        def remove(socket)
          @mutex.synchronize { @sockets.delete(socket) }
        end

        def reload(context)
          previous = @mutex.synchronize do
            old = @context
            @context = context
            return if old.equal?(context) || (!TLS.client_auth_required?(old) && !TLS.client_auth_required?(context))

            @sockets.keys
          end
          previous.each do |socket|
            socket.close
          rescue IOError, SystemCallError
            nil
          end
        end
      end

      # One admission table per listener. The owner serializes access.
      class Handshakes
        # Seconds for the first bytes of the ClientHello.
        FIRST_BYTES = 3.0
        # With the table full, a handshake of this age gives way.
        EVICT_AFTER = 1.0

        def initialize(server, proxy_protocol)
          @server = server
          @proxy_protocol = proxy_protocol
          @total = 0
          @peers = {}
          # The sockets in the order of their start, and those that gave way.
          @sockets = {}
          @evicted = {}
        end

        # raw is the socket that finish takes as well.
        # @rbs return: bool
        def start(address, raw = nil)
          config = @server.config
          proxy = config.proxy
          if @proxy_protocol && (!proxy || !proxy.trusted?(address))
            @server.counters.count("tls.proxy_v2_failed")
            return false
          end
          return false unless @proxy_protocol || admit_peer(address)
          if @total >= config.max_handshakes && !evict
            release_peer(address) unless @proxy_protocol
            @server.counters.count("refused.handshake")
            return false
          end
          @total += 1
          @sockets[raw] = Process.clock_gettime(Process::CLOCK_MONOTONIC) if raw
          true
        end

        #: (String) -> bool
        def admit_peer(address)
          address = peer_key(address)
          count = @peers.fetch(address, 0)
          limit = @server.config.max_handshakes_per_address
          if limit > 0 && count >= limit
            @server.counters.count("refused.handshake")
            return false
          end
          @peers[address] = count + 1
          true
        end

        # @rbs return: void
        def finish(address, raw = nil)
          @sockets.delete(raw)
          @total -= 1 unless @evicted.delete(raw)
          release_peer(address) if address
        end

        def release_peer(address)
          address = peer_key(address)
          count = @peers.fetch(address) - 1
          if count == 0
            @peers.delete(address)
          else
            @peers[address] = count
          end
          nil
        end

        private

        # Ends the oldest handshake. A client finishes its own in a few
        # round trips, and one that holds the slot is older.
        #: () -> bool
        def evict
          @sockets.each do |raw, started|
            return false if Process.clock_gettime(Process::CLOCK_MONOTONIC) - started < EVICT_AFTER

            @sockets.delete(raw)
            @evicted[raw] = true
            @total -= 1
            @server.counters.count("evicted.handshake")
            begin
              # The thread or fiber of the handshake sees the end and closes.
              raw.shutdown
            rescue IOError, SystemCallError
              nil
            end
            return true
          end
          false
        end

        def peer_key(address)
          return address unless address.include?(":")

          ip = Networks::Address.new
          return address unless ip.parse(address, 0, address.bytesize) && ip.size == 16

          "#{ip.a}:#{ip.b}"
        end
      end

      # The accept loop of one TLS listening socket. Each accepted
      # socket makes its handshake on a thread of its own, within
      # Config#preface_timeout seconds, so a slow handshake does not
      # hold the accept loop.
      class Listener < Server::Listener
        # socket is the listening TCP socket. The signature is left to
        # inference.
        # @rbs return: void
        def initialize(server, socket, context, proxy_protocol: false)
          super(server, socket, false)
          TLS.align_protocol(context, server.config)
          @context = context
          @proxy_protocol = proxy_protocol
          @mutex = Mutex.new
          @connections = Connections.new(context)
          @handshakes = Handshakes.new(server, proxy_protocol)
          @threads = []
        end

        # Stops accepting, then waits up to STOP_WAIT seconds for the
        # handshakes in progress, so that their connections are drained
        # with the others.
        #: () -> void
        def stop
          super
          threads = @mutex.synchronize { @threads.dup }
          deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + STOP_WAIT
          threads.each do |thread|
            left = deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
            thread.join(left > 0.0 ? left : 0.0)
          end
          nil
        end

        STOP_WAIT = 1.0

        # Reconnect clients when reloading mutual TLS.
        # @rbs return: void
        def reload_tls(context)
          TLS.align_protocol(context, @server.config)
          @mutex.synchronize do
            @connections.reload(context)
            @context = context
          end
          nil
        end

        private

        # @rbs return: void
        def accept_loop
          each_accepted do |raw, address|
            unless @mutex.synchronize { @handshakes.start(address, raw) }
              raw.close
              next
            end
            begin
              thread = Thread.new(raw, address) { |socket, peer| handshake(socket, peer) }
              @mutex.synchronize do
                @threads.select!(&:alive?)
                @threads << thread
              end
            rescue ThreadError
              @mutex.synchronize { @handshakes.finish(@proxy_protocol ? nil : address, raw) }
              raw.close
            end
          end
        end

        # @rbs peer: String
        # @rbs return: void
        def handshake(raw, peer)
          Thread.current.name = "tana-tls-handshake"
          address = peer
          counted = @proxy_protocol ? nil : peer
          deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + @server.config.preface_timeout
          if @proxy_protocol
            address = ProxyV2.read(raw, deadline, address)
            unless address.nil?
              unless @mutex.synchronize { @handshakes.admit_peer(address) }
                raw.close
                return
              end
              counted = address
            end
          end
          # One at a time: the first socket of a context sets the
          # context up.
          context = nil
          ssl = @mutex.synchronize do
            context = @context
            OpenSSL::SSL::SSLSocket.new(raw, context)
          end
          left = deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
          unless left > 0.0 && raw.wait_readable(left < Handshakes::FIRST_BYTES ? left : Handshakes::FIRST_BYTES)
            @server.counters.count("timeout.handshake")
            raw.close
            return
          end
          done = false
          until done
            result = ssl.accept_nonblock(exception: false)
            if result == :wait_readable || result == :wait_writable
              left = deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
              ready = left > 0.0 && (result == :wait_readable ? raw.wait_readable(left) : raw.wait_writable(left))
              unless ready
                @server.counters.count("timeout.handshake")
                raw.close
                return
              end
            else
              done = true
            end
          end
          peer_state = Server::TLS.verify_peer(ssl, context)
          if peer_state == Server::TLS::PEER_REJECTED
            @server.counters.count("tls.handshake_failed")
            raw.close
            return
          end
          socket = Server::TLS::Socket.new(ssl, raw, @server.config.write_timeout)
          unless @connections.add(socket, context)
            socket.close
            return
          end
          @server.accepted(socket, address, Request::HTTPS, peer_state == Server::TLS::PEER_VERIFIED, @proxy_protocol)
        rescue Error => e
          @server.counters.count(e.rule == "PROXY-V2-TIMEOUT" ? "timeout.handshake" : "tls.proxy_v2_failed")
          begin
            raw.close
          rescue IOError, SystemCallError
            nil
          end
        rescue OpenSSL::SSL::SSLError, IOError, SystemCallError
          @server.counters.count("tls.handshake_failed")
          begin
            raw.close
          rescue IOError, SystemCallError
            nil
          end
        ensure
          @mutex.synchronize { @handshakes.finish(counted, raw) }
        end
      end
    end
  end
end
