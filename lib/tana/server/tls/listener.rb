require "openssl"
require "socket"
require "tana/request"
require "tana/server/listener"
require "tana/server/proxy_v2"
require "tana/server/tls/socket"

module Tana
  class Server
    module TLS
      # One admission table per listener. The owner serializes access.
      class Handshakes
        def initialize(server, proxy_protocol)
          @server = server
          @proxy_protocol = proxy_protocol
          @total = 0
          @peers = {}
        end

        #: (String) -> bool
        def start(address)
          config = @server.config
          proxy = config.proxy
          if @proxy_protocol && (!proxy || !proxy.trusted?(address))
            @server.counters.count("tls.proxy_v2_failed")
            return false
          end
          if @total >= config.max_handshakes
            @server.counters.count("refused.handshake")
            return false
          end
          unless @proxy_protocol
            return false unless admit_peer(address)
          end
          @total += 1
          true
        end

        #: (String) -> bool
        def admit_peer(address)
          count = @peers.fetch(address, 0)
          limit = @server.config.max_handshakes_per_address
          if limit > 0 && count >= limit
            @server.counters.count("refused.handshake")
            return false
          end
          @peers[address] = count + 1
          true
        end

        #: (String?) -> void
        def finish(address)
          @total -= 1
          return if address.nil?

          count = @peers.fetch(address) - 1
          if count == 0
            @peers.delete(address)
          else
            @peers[address] = count
          end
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
          @context = context
          @proxy_protocol = proxy_protocol
          @mutex = Mutex.new
          @handshakes = Handshakes.new(server, proxy_protocol)
        end

        # Swaps the SSLContext used for new handshakes without
        # affecting existing connections.
        # @rbs return: void
        def reload_tls(context)
          @mutex.synchronize { @context = context }
          nil
        end

        private

        # @rbs return: void
        def accept_loop
          each_accepted do |raw, address|
            unless @mutex.synchronize { @handshakes.start(address) }
              raw.close
              next
            end
            begin
              Thread.new(raw, address) { |socket, peer| handshake(socket, peer) }
            rescue ThreadError
              @mutex.synchronize { @handshakes.finish(@proxy_protocol ? nil : address) }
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
          peer_state = TLS.verify_peer(ssl, context)
          if peer_state == TLS::PEER_REJECTED
            @server.counters.count("tls.handshake_failed")
            raw.close
            return
          end
          @server.accepted(Socket.new(ssl, raw, @server.config.write_timeout), address, Request::HTTPS, peer_state == TLS::PEER_VERIFIED)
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
          @mutex.synchronize { @handshakes.finish(counted) }
        end
      end
    end
  end
end
