require "tana/server/address_slots"
require "digest/sha1"
require "socket"
require "tana"
require "tana/body"
require "tana/error"
require "tana/fields"
require "tana/http1/chunked"
require "tana/http1/request"
require "tana/http2/connection"
require "tana/http2/field_name"
require "tana/http2/frame"
require "tana/http2/hpack/block"
require "tana/http2/request_fields"
require "tana/request"
require "tana/response"
require "tana/server/config"
require "tana/server/response_budget"
require "tana/server/spool_budget"
require "tana/server/http1"
require "tana/server/listener"
require "tana/server/metrics"
require "tana/server/proxy"
require "tana/server/scheduler"
require "tana/transport"
require "tana/websocket"
require "tana/websocket/connection"

module Tana
  class Server
    # Single-threaded CRuby Fiber/reactor server supporting HTTP/2,
    # HTTP/1.1 (keep-alive, Content-Length, chunked, trailers), WebSockets
    # (RFC 8441 and RFC 6455), and TLS on the same listener with zero
    # per-request mutexes and unlimited concurrent I/O fibers.
    class Reactor
      include RequestLog

      WAKE_SIGNAL = Class.new(StandardError)
      EMPTY = "".freeze
      HTTP1_0 = " HTTP/1.0".freeze
      HTTP1_1 = " HTTP/1.1".freeze
      FIRST_LINE_LIMIT = 8192
      READ_SIZE = 65_536

      # Lock-free counters for the single-threaded reactor, matching
      # Tana::Server::Counters's public interface.
      class Counters
        attr_reader :connections_active, :connections_total, :requests_active, :requests_total

        def initialize
          @connections_active = 0
          @connections_total = 0
          @requests_active = 0
          @requests_total = 0
          @events = {}
          @histograms = Array.new(Server::Counters::HISTOGRAM_SIZE, 0)
        end

        def connection_started
          @connections_active += 1
          @connections_total += 1
        end

        def connection_finished
          @connections_active -= 1
        end

        def request_started(event_name = nil, _stripe = 0)
          @requests_active += 1
          @requests_total += 1
          @events[event_name] = (@events[event_name] || 0) + 1 if event_name
        end

        def request_finished(_stripe = 0)
          @requests_active -= 1
        end

        def count(name, _stripe = 0)
          @events[name] = (@events[name] || 0) + 1
        end

        def event(name)
          @events[name] || 0
        end

        def events_snapshot
          @events.dup
        end

        # As Tana::Server::Counters#observe.
        def observe(duration, queue_wait, _stripe = 0)
          duration_us = [(duration * 1_000_000.0).to_i, 0].max
          queue_us = [(queue_wait * 1_000_000.0).to_i, 0].max
          @histograms[Server::Counters::DURATION_AT + Server::Counters.bucket(duration_us)] += 1
          @histograms[Server::Counters::DURATION_SUM] += duration_us
          @histograms[Server::Counters::QUEUE_AT + Server::Counters.bucket(queue_us)] += 1
          @histograms[Server::Counters::QUEUE_SUM] += queue_us
        end

        def histograms
          @histograms.dup
        end

        def title
          "tana: connections #{@connections_active}/#{@connections_total} requests #{@requests_active}/#{@requests_total}"
        end
      end

      # Lifecycle checks the loop heartbeat in place of pool workers.
      class Watchdog
        def initialize(reactor)
          @reactor = reactor
        end

        def stuck?
          return true unless @reactor.alive?

          scheduler = @reactor.scheduler
          return false unless scheduler.respond_to?(:last_tick)

          limit = @reactor.config.stuck_after
          limit > 0 && Process.clock_gettime(Process::CLOCK_MONOTONIC) - scheduler.last_tick > limit
        end
      end

      ListenerEntry = Struct.new(:socket, :unix, :tls_context, :proxy_protocol, :path, :handshakes, :tls_connections)

      attr_reader :header_budget, :body_budget, :spool_budget, :response_budget, :head_buffer
      attr_reader :app, :config, :counters, :scheduler, :pool

      def initialize(app, config = Config.new)
        @app = app
        @config = config
        # A nonblocking read is copied into the connection before the next yield.
        @http1_parser = nil
        @head_buffer = String.new(encoding: Encoding::BINARY, capacity: Server::HTTP1::Serving::READ_SIZE)
        @body_budget = BodyBudget.new(config)
        @header_budget = HeaderBudget.new(config)
        @spool_budget = SpoolBudget.new(config)
        @response_budget = ResponseBudget.new(config)
        @counters = Counters.new
        @pool = Watchdog.new(self)
        @listeners = []
        @listeners_closed = false
        @connections = {}
        @pending = {}
        @next_id = 0
        @connection_slots = AddressSlots.new
        @tunnel_slots = AddressSlots.new
        @request_slots = AddressSlots.new
        @requests = 0
        @tunnels = 0
        @date_second = 0
        @date_text = EMPTY
        @draining = false
        @stopping = false
        @scheduler = nil
        @commands = nil
        @owner = nil
        @thread = nil
      end

      def listen_tcp(host, port, reuse_port: false)
        socket =
          if reuse_port
            require "tana/server/socket_activation"
            SocketActivation.bind_tcp(host, port, reuse_port: true)
          else
            TCPServer.new(host, port)
          end
        @listeners << ListenerEntry.new(socket, false, nil, false, nil, nil)
        socket.local_address.ip_port
      end

      def listen_unix(path, mode: 0o600)
        socket = Server::Listener.bind_unix(path, mode: mode)
        @listeners << ListenerEntry.new(socket, true, nil, false, path, nil)
      end

      # Swaps the SSLContext of all TLS listeners for new handshakes.
      def reload_tls(context)
        sync_on_reactor do
          @listeners.each do |entry|
            next unless entry.tls_context

            TLS.align_protocol(context, @config)
            entry.tls_connections.reload(context)
            entry.tls_context = context
          end
        end
        nil
      end

      def listen_tls(host, port, context, proxy_protocol: false, reuse_port: false)
        require "tana/server/tls"
        socket =
          if reuse_port
            require "tana/server/socket_activation"
            SocketActivation.bind_tcp(host, port, reuse_port: true)
          else
            TCPServer.new(host, port)
          end
        TLS.align_protocol(context, @config)
        @listeners << ListenerEntry.new(socket, false, context, proxy_protocol, nil, TLS::Handshakes.new(self, proxy_protocol), TLS::Connections.new(context))
        socket.local_address.ip_port
      end

      def listen_fd(fd, tls_context: nil, proxy_protocol: false, unlink: false)
        require "tana/server/socket_activation"
        socket = SocketActivation.wrap(fd)
        unix = socket.is_a?(UNIXServer)
        if tls_context && !unix
          listen_tls_socket(socket, tls_context, proxy_protocol: proxy_protocol)
        else
          listen_socket(socket, unix: unix, unlink: unlink)
          unix ? 0 : socket.local_address.ip_port
        end
      end

      def listen_socket(socket, unix: false, unlink: unix)
        path = unix && unlink ? socket.path : nil
        @listeners << ListenerEntry.new(socket, unix, nil, false, path, nil)
      end

      def listen_tls_socket(socket, context, proxy_protocol: false)
        require "tana/server/tls"
        TLS.align_protocol(context, @config)
        @listeners << ListenerEntry.new(socket, false, context, proxy_protocol, nil, TLS::Handshakes.new(self, proxy_protocol), TLS::Connections.new(context))
        socket.local_address.ip_port
      end

      # Starts the reactor on a dedicated thread and returns once accept
      # fibers are running.
      def start
        ready = Thread::Queue.new
        @thread = Thread.new do
          Thread.current.name = "tana-reactor"
          run_loop(ready)
        ensure
          ready.close
        end
        @thread.value unless ready.pop
        nil
      end

      # Runs the reactor on the calling thread until stop/drain finishes.
      def run
        run_loop(nil)
      end

      def drain
        @draining = true
        post_on_reactor do
          @connections.each_value { |conn| conn.goaway if conn.respond_to?(:goaway) }
        end
        sleep(@config.goaway_delay) if @config.goaway_delay > 0
        stop(@config.drain_timeout)
      end

      # Closes the listeners and leaves the connections open, as
      # Server#stop_accepting.
      def stop_accepting
        post_on_reactor { close_listeners }
        nil
      end

      def stop(timeout = 5.0)
        @stopping = true
        post_on_reactor do
          close_listeners
          close_pending
          @connections.each_value do |conn|
            conn.going_away
          rescue IOError, SystemCallError
            nil
          end
          close_commands_if_idle
          if @commands && !@commands.closed? && !@drained
            @drained = Thread::Queue.new
            Fiber.schedule do
              @drained.pop(timeout: timeout) if timeout > 0
              force_close unless @commands.closed?
            end
          end
        end
        if @thread && @thread != Thread.current
          unless @thread.join(timeout)
            post_on_reactor { force_close }
            @thread.join(1.0)
          end
        end
        nil
      end

      def healthy?
        !stopping? && !@pool.stuck?
      end

      def alive?
        !@commands&.closed? && (@owner.nil? || @owner.alive?)
      end

      def stopping?
        @draining || @stopping
      end

      def take_http1_parser
        parser = @http1_parser
        @http1_parser = nil
        parser || Tana::HTTP1::Request.new
      end

      def recycle_http1_parser(parser)
        @http1_parser = parser
      end

      def yield_turn
        @scheduler.respond_to?(:yield_fiber) ? @scheduler.yield_fiber : sleep(0)
      end

      def connection_count
        @connections.size + @pending.size
      end

      def tunnel_started(key)
        return false if @tunnels >= @config.max_tunnels

        return false unless @tunnel_slots.take(key, @config.max_tunnels_per_address)

        @tunnels += 1
        true
      end

      def tunnel_finished(key)
        @tunnel_slots.release(key)
        @tunnels -= 1
      end

      # Counts a request that runs in a fiber of its own. False at the limit
      # of Config#max_active_requests or of its share for an address.
      def request_admitted(key)
        limit = @config.max_active_requests
        return false if limit > 0 && @requests >= limit
        return false unless @request_slots.take(key, limit > 0 ? @config.max_active_requests_per_address : 0)

        @requests += 1
        true
      end

      def request_done(key)
        @requests -= 1
        @request_slots.release(key)
      end

      def next_connection_id
        @next_id += 1
      end

      def date
        second = Process.clock_gettime(Process::CLOCK_REALTIME, :second)
        return @date_text if @date_second == second

        @date_second = second
        @date_text = Time.at(second).utc.strftime("%a, %d %b %Y %H:%M:%S GMT").freeze
      end

      #: (String?, Fields, ?bool, ?bool) -> String?
      def client_address(peer_address, fields, tls_verified = false, proxy_protocol = false)
        proxy = @config.proxy
        proxy ? proxy.client_address(peer_address, fields, tls_verified, proxy_protocol) : peer_address
      end

      #: (Request, String?, Fields, String, ?bool, ?bool) -> void
      def apply_proxy(request, peer_address, fields, scheme, tls_verified = false, proxy_protocol = false)
        proxy = @config.proxy
        if proxy
          proxy.apply(request, peer_address, fields, scheme, tls_verified, proxy_protocol)
        else
          request.remote_address = peer_address
          request.hop_scheme = scheme
        end
      end

      # Integer values only, as Server#stats, for one type under Spinel.
      #: () -> Hash[String, Integer]
      def stats
        {
          "body_buffered_bytes" => @body_budget.used || 0,
          "body_spooled_bytes" => @spool_budget.used || 0,
          "connections_active" => @counters.connections_active || 0,
          "connections_total" => @counters.connections_total || 0,
          "requests_active" => @counters.requests_active || 0,
          "requests_total" => @counters.requests_total || 0,
          "fibers_active" => @scheduler&.respond_to?(:active) ? @scheduler.active.to_i : 0,
          "max_connections" => @config.max_connections || 0,
          "tunnels" => @tunnels || 0,
        }
      end

      def error(err, context)
        handler = @config.error_handler
        if handler
          begin
            handler.call(err, context)
          rescue SystemExit, SignalException
            raise
          rescue Exception
            nil
          end
        else
          $stderr.write("tana: #{RequestLog.escape_log_line(context)}: #{err.class}: #{RequestLog.escape_log_line(err.message)}\n")
        end
      end

      def register_connection(id, conn)
        @connections[id] = conn
      end

      def unregister_connection(id)
        @connections.delete(id)
        close_commands_if_idle
      end

      def on_reactor?
        @owner.nil? || Thread.current == @owner
      end

      def post_on_reactor(&block)
        if on_reactor?
          block.call
        elsif @commands
          @commands << block
        else
          @scheduler.post(&block)
        end
      rescue ClosedQueueError
        nil
      end

      # A blocking write may span several flow-control waits.
      def call_on_reactor(&operation)
        raise Error.new("STREAM-CANCELLED", "reactor stopped") unless alive?
        return operation.call if on_reactor?

        done = Queue.new
        post_on_reactor do
          begin
            operation.call
            done << true
          rescue StandardError => error
            done << error
          end
        end
        loop do
          result = done.pop(timeout: 0.1)
          return if result == true
          raise result if result
          raise Error.new("STREAM-CANCELLED", "reactor stopped") unless alive?
        end
      end

      def sync_on_reactor(&block)
        if on_reactor?
          block.call
          return
        end
        return unless alive?

        done = Queue.new
        post_on_reactor do
          begin
            block.call
          ensure
            done << true
          end
        end
        done.pop(timeout: 0.25)
      rescue ClosedQueueError
        nil
      end

      private

      def build_scheduler(max_wait, &on_error)
        choice = @config.respond_to?(:selector) ? @config.selector : :auto
        case choice
        when :select
          Scheduler.new(max_wait: max_wait, &on_error)
        when :io_event
          require "tana/server/scheduler/io_event"
          IOEventScheduler.new(max_wait: max_wait, &on_error)
        else
          begin
            require "tana/server/scheduler/io_event"
            IOEventScheduler.new(max_wait: max_wait, &on_error)
          rescue LoadError
            Scheduler.new(max_wait: max_wait, &on_error)
          end
        end
      end

      def close_commands_if_idle
        return unless @stopping && @connections.empty? && @pending.empty?

        @commands&.close
        @drained&.close
      end

      def force_close
        @connections.each_value do |conn|
          conn.close
        rescue IOError, SystemCallError
          nil
        end
        @commands&.close
      end

      def close_pending
        @pending.each_value do |raw|
          raw.close unless raw.closed?
        rescue IOError, SystemCallError
          nil
        end
      end

      def close_listeners
        return if @listeners_closed

        @listeners_closed = true
        @listeners.each do |entry|
          begin
            entry.socket.close unless entry.socket.closed?
          rescue IOError, SystemCallError
            nil
          end
          begin
            File.unlink(entry.path) if entry.unix && entry.path && File.socket?(entry.path)
          rescue SystemCallError
            nil
          end
        end
      end

      def run_loop(ready_queue)
        @owner = Thread.current
        existing = Fiber.scheduler
        own_scheduler = existing.nil?
        if own_scheduler
          limit = @config.stuck_after
          max_wait = limit > 0 && limit < 2 ? limit / 2.0 : 1.0
          @scheduler = build_scheduler(max_wait) do |exception|
            error(exception, "reactor fiber")
          end
          Fiber.set_scheduler(@scheduler)
        else
          @scheduler = existing
          @commands = Thread::Queue.new
          Fiber.schedule { run_commands } if Fiber.current.blocking?
        end

        @listeners.each do |entry|
          Fiber.schedule { accept_loop(entry) }
        end

        ready_queue << true if ready_queue
        if own_scheduler
          @scheduler.run
        elsif !Fiber.current.blocking?
          run_commands
        end
      ensure
        if own_scheduler
          @scheduler&.shutdown
          close_listeners
          close_pending
          Fiber.set_scheduler(nil)
        end
      end

      def run_commands
        while (command = @commands.pop)
          command.call
        end
      end

      def accept_loop(entry)
        server_socket = entry.socket
        size = @config.send_buffer_size
        clustered = @config.worker_id >= 0
        remaining = 1
        until @stopping
          begin
            raw = server_socket.accept_nonblock(exception: false)
          rescue Errno::ECONNABORTED, Errno::ECONNRESET
            next
          rescue IOError, SystemCallError
            break if @stopping || server_socket.closed?

            @counters.count("refused.accept")
            sleep(0.05)
            next
          end
          if raw == :wait_readable
            break if @stopping

            remaining = 1
            server_socket.wait_readable(1.0)
            next
          end
          limit = @config.max_connections
          if limit > 0 && connection_count >= limit
            @counters.count("refused.connection")
            raw.close
          else
            schedule_connection(raw, entry, size)
            next unless clustered

            remaining -= 1
            if remaining == 0
              yield_turn
              # Take a pair only when the previous batch finished in one turn.
              remaining = connection_count == 0 ? 2 : 1
            end
          end
        end
      rescue IOError, SystemCallError
        raise unless @stopping || @listeners_closed
      end

      def schedule_connection(raw, entry, size)
        id = next_connection_id
        @pending[id] = raw
        @counters.connection_started
        Fiber.schedule { handle_connection(raw, entry, size, id) }
      end

      def handle_connection(raw, entry, size, id)
        io = raw
        scheme = Request::HTTP
        handshake_started = false
        counted_peer = nil
        begin
          return if @stopping

          Server::Listener.send_buffer(raw, size)
          address = nil
          unless entry.unix
            raw.setsockopt(Socket::IPPROTO_TCP, Socket::TCP_NODELAY, 1)
            address = Server::Listener.peer_address(raw.remote_address.ip_address)
          end
          tls_verified = false
          proxy_protocol = false
          tls_context = entry.tls_context
          if tls_context
            return unless entry.handshakes.start(address, raw)

            handshake_started = true
            counted_peer = address unless entry.proxy_protocol
            scheme = Request::HTTPS
            deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + @config.preface_timeout
            if entry.proxy_protocol
              address = Server::ProxyV2.read(raw, deadline, address)
              unless address.nil?
                return unless entry.handshakes.admit_peer(address)

                counted_peer = address
              end
            end
            ssl = OpenSSL::SSL::SSLSocket.new(raw, tls_context)
            left = deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
            unless left > 0.0 && raw.wait_readable(left < Server::TLS::Handshakes::FIRST_BYTES ? left : Server::TLS::Handshakes::FIRST_BYTES)
              @counters.count("timeout.handshake")
              return
            end
            done = false
            until done
              result = ssl.accept_nonblock(exception: false)
              if result == :wait_readable || result == :wait_writable
                left = deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
                ready = left > 0.0 && (result == :wait_readable ? raw.wait_readable(left) : raw.wait_writable(left))
                unless ready
                  @counters.count("timeout.handshake")
                  return
                end
              else
                done = true
              end
            end
            peer_state = Server::TLS.verify_peer(ssl, tls_context)
            if peer_state == Server::TLS::PEER_REJECTED
              @counters.count("tls.handshake_failed")
              return
            end
            tls_verified = peer_state == Server::TLS::PEER_VERIFIED
            proxy_protocol = entry.proxy_protocol
            io = Server::TLS::Socket.new(ssl, raw, @config.write_timeout)
            return unless entry.tls_connections.add(io, tls_context)
          end
        ensure
          entry.handshakes.finish(counted_peer, raw) if handshake_started
        end

        key = address && BodyBudget.address_key(address)
        unless @connection_slots.take(key, @config.max_connections_per_address)
          @counters.count("refused.connection")
          return
        end
        admitted = true
        first = String.new(encoding: Encoding::BINARY)
        protocol = sniff_protocol(io, first)
        return if protocol == 0 || @stopping
        return if io.respond_to?(:alpn_protocol) && Server.alpn_mismatch?(io.alpn_protocol, protocol)
        if protocol == 2 && @config.protocol == :h1
          return if first.start_with?("PRI ")

          protocol = 400
        end
        if protocol > 2
          @counters.count("rejected.input")
          Server.refuse_first_line(io, protocol, @config.linger_timeout, date)
          return
        end

        connection = protocol == 1 ? HTTP1Connection : HTTP2Session
        conn = connection.new(self, io, address, scheme, id, first, tls_verified, proxy_protocol)
        @pending.delete(id)
        register_connection(id, conn)
        conn.run
      rescue Error => e
        @counters.count(e.rule == "PROXY-V2-TIMEOUT" ? "timeout.handshake" : "tls.proxy_v2_failed")
      rescue IOError, SystemCallError
        nil
      rescue StandardError => e
        if defined?(OpenSSL::SSL::SSLError) && e.is_a?(OpenSSL::SSL::SSLError)
          @counters.count("tls.handshake_failed")
        else
          error(e, "reactor connection")
        end
      ensure
        @connection_slots.release(key) if admitted
        @pending.delete(id)
        unregister_connection(id)
        @counters.connection_finished
        begin
          io.close
        rescue IOError, SystemCallError
          nil
        end
        close_commands_if_idle
      end

      # Sniffs first bytes: 0 = closed/timeout, 1 = HTTP/1.x, 2 = HTTP/2,
      # 400 or 414 = an HTTP/1.x line to refuse.
      def sniff_protocol(io, first)
        scratch = @head_buffer
        deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + @config.preface_timeout
        while true
          result = io.read_nonblock(4096, scratch, exception: false)
          return 0 if result.nil?

          if result == :wait_readable
            return 0 if @stopping

            left = deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
            if left <= 0.0
              @counters.count("timeout.preface")
              return 0
            end
            unless io.wait_readable(left < 1.0 ? left : 1.0)
              next if Process.clock_gettime(Process::CLOCK_MONOTONIC) < deadline && !@stopping

              @counters.count("timeout.preface") unless @stopping
              return 0
            end
          else
            scanned = first.bytesize
            first.append_as_bytes(scratch)
            proto = classify_first_bytes(first, scanned)
            return proto if proto != 0
          end
        end
      end

      # The bytes before scanned are checked, and the last can be a CR.
      def classify_first_bytes(first, scanned = 0)
        length = first.bytesize
        i = 0
        while i < length && i < 4 && first.getbyte(i) == HTTP2::Frame::PREFACE.getbyte(i)
          i += 1
        end
        return 2 if i == 4
        return 0 if i == length

        i = scanned > 4 ? scanned - 1 : 0
        while i < length
          byte = first.getbyte(i)
          break if byte == 0x0d
          return Server.first_line_status(first, byte) if byte < 0x20 || byte >= 0x7f || i >= FIRST_LINE_LIMIT

          i += 1
        end
        return 0 if i + 1 >= length
        return 2 if first.getbyte(i + 1) != 0x0a || i < HTTP1_0.bytesize

        version = first.byteslice(i - HTTP1_0.bytesize, HTTP1_0.bytesize)
        version == HTTP1_0 || version == HTTP1_1 ? 1 : 2
      end

    end
  end
end

require "tana/server/reactor/http1"
require "tana/server/reactor/http2"
