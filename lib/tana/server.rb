require "tana/server/address_slots"
require "socket"
require "tana/fields"
require "tana/server/config"
require "tana/server/spool_budget"
require "tana/server/counters"
require "tana/server/input_limit"
require "tana/server/listener"
require "tana/server/pool"
require "tana/server/output_waits"
require "tana/server/proxy"
require "tana/server/request_log"
require "tana/server/response_budget"
require "tana/server/session"

module Tana
  # An HTTP/2 server for a native app: an object with
  # call(request, response). Cleartext HTTP/2 with prior knowledge, on
  # TCP and UNIX socket listeners.
  class Server
    include RequestLog

    # Immutable pair for lock-free reads of the cached HTTP Date header.
    class DateStamp
      attr_reader :second #: Integer
      attr_reader :text #: String

      #: (Integer, String) -> void
      def initialize(second, text)
        @second = second
        @text = text
      end
    end

    attr_reader :header_budget, :body_budget
    attr_reader :spool_budget
    attr_reader :response_budget
    attr_reader :output_waits #: OutputWaits
    attr_reader :app
    attr_reader :config #: Config
    attr_reader :pool #: Pool
    attr_reader :counters #: Counters

    # app is an object with call(request, response). The signature is
    # left to inference, so the app has the type of the one app class
    # of the program.
    # @rbs return: void
    def initialize(app, config = Config.new)
      @app = app
      @config = config
      @body_budget = BodyBudget.new(config)
      @header_budget = HeaderBudget.new(config)
      @spool_budget = SpoolBudget.new(config)
      @response_budget = ResponseBudget.new(config)
      @pool = Pool.new(config.max_threads, config.max_queue, config.queue_timeout, config.stuck_after)
      @pool.app_priority = config.app_priority
      @output_waits = OutputWaits.new(@pool, config.max_threads)
      @counters = Counters.new
      @mutex = Mutex.new
      @listeners = []
      @sessions = {}
      @connections = 0
      @next_id = 0
      @connection_slots = AddressSlots.new
      @tunnel_slots = AddressSlots.new
      @tunnels = 0
      @date_stamp = DateStamp.new(0, "".freeze)
      @stopping = false
      @closed = false
      @http1_handler = nil
      @http1_reported = false
    end

    # Adds a TCP listener. Returns the port, which is the port the
    # system chose when port is 0.
    #: (String, Integer) -> Integer
    def listen_tcp(host, port)
      socket = TCPServer.new(host, port)
      @listeners << Listener.new(self, socket, false)
      socket.local_address.ip_port
    end

    #: (String, ?mode: Integer) -> void
    def listen_unix(path, mode: 0o600)
      @listeners << Listener.new(self, Server::Listener.bind_unix(path, mode: mode), true)
    end

    # Adds a listener with start and stop: Tana::Server::TLS.listen
    # adds its listener this way.
    #: (Listener) -> void
    def add_listener(listener)
      @listeners << listener
    end

    # Starts the accept threads and returns.
    #: () -> void
    def start
      @listeners.each { |listener| listener.start }
    end

    # Swaps the SSLContext of all TLS listeners for new handshakes.
    # @rbs return: void
    def reload_tls(context)
      @listeners.each { |listener| listener.reload_tls(context) }
      nil
    end

    # Shuts down in the two steps of RFC 9113 6.8. The health path
    # answers 503 and each connection gets the first GOAWAY. After
    # goaway_delay seconds the listeners close and each connection gets
    # the final GOAWAY. Then waits up to drain_timeout seconds for the
    # open requests and closes the connections.
    #: () -> void
    def drain
      @mutex.synchronize { @stopping = true }
      each_session { |session| session.goaway }
      sleep(@config.goaway_delay)
      stop(@config.drain_timeout)
    end

    # Stops the listeners and leaves the connections open. A cluster
    # worker that recycles calls it before drain: the other workers
    # take the new connections on the shared socket.
    #: () -> void
    def stop_accepting
      @listeners.each { |listener| listener.stop }
      nil
    end

    # The longest wait in stop for the first bytes of the connections
    # accepted just before the listeners stopped.
    SNIFF_WAIT = 0.5

    # Stops the listeners, sends the final GOAWAY on each connection and
    # waits up to timeout seconds for the open requests. Then closes the
    # connections. A connection with no bytes yet gets up to SNIFF_WAIT
    # seconds to show its protocol, so that its first request is served.
    #: (?Float) -> void
    def stop(timeout = 5.0)
      @mutex.synchronize { @stopping = true }
      @listeners.each { |listener| listener.stop }
      @mutex.synchronize { @closed = true }
      sniff_deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + SNIFF_WAIT
      each_session { |session| session.await_protocol(sniff_deadline) }
      each_session { |session| session.drain }
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + timeout
      handler = @http1_handler
      handler.stop(deadline) unless handler.nil?
      each_session do |session|
        left = deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
        session.join(left > 0 ? left : 0.0)
        session.close
      end
      @pool.stop
    end

    # False while the server shuts down and while a request is stuck.
    # The health path answers 503 then.
    #: () -> bool
    def healthy?
      !stopping? && !@pool.stuck?
    end

    # Called by Session for an extended CONNECT request: counts the
    # tunnel. False at the limit of Config#max_tunnels.
    #: (String) -> bool
    def tunnel_started(key)
      started = false
      @mutex.synchronize do
        if @tunnels < @config.max_tunnels && @tunnel_slots.take(key, @config.max_tunnels_per_address)
          @tunnels += 1
          started = true
        end
      end
      started
    end

    #: (String) -> void
    def tunnel_finished(key)
      @mutex.synchronize do
        @tunnel_slots.release(key)
        @tunnels -= 1
      end
      nil
    end

    # The number of a connection that is no Session: a WebSocket
    # connection over HTTP/1.1.
    #: () -> Integer
    def next_connection_id
      @mutex.synchronize { @next_id += 1 }
    end

    #: () -> bool
    def stopping?
      @mutex.synchronize { @stopping }
    end

    #: () -> Integer
    def connection_count
      @mutex.synchronize { @sessions.length }
    end

    # Called by Listener and Session.

    # @rbs return: void
    def accepted(io, peer_address, scheme = Request::HTTP, tls_verified = false, proxy_protocol = false)
      session = nil
      @mutex.synchronize do
        limit = @config.max_connections
        if @closed
          nil
        elsif (limit <= 0 || @connections < limit) && @connection_slots.take(connection_key(peer_address), @config.max_connections_per_address)
          @connections += 1
          @next_id += 1
          session = Session.new(io, self, peer_address, @next_id, scheme, tls_verified, proxy_protocol)
          @sessions[session.id] = session
        end
      end
      if session.nil?
        @counters.count("refused.connection")
        begin
          io.close
        rescue IOError, SystemCallError
          nil
        end
        return
      end
      @counters.connection_started
      session.start
    end

    # The handler of connections that start with HTTP/1.x bytes, with
    # call(io, peer_address, scheme, bytes) and stop(deadline), or nil.
    # Tana::Server::Upgrade.enable sets it. The signature is left to
    # inference.
    attr_accessor :http1_handler

    HTTP2_REQUIRED = (
      "This server (Tana) speaks HTTP/2, and the request came as HTTP/1.x.\n" \
      "Set the proxy in front of the server to speak HTTP/2 to it.\n"
    ).freeze

    # Called by Session for a connection whose first bytes are not the
    # HTTP/2 preface: the handler takes the socket, or the client gets
    # a 426 that says the server speaks HTTP/2. bytes are the bytes
    # read so far. The signature is left to inference.
    # @rbs return: void
    def http1(io, peer_address, scheme, bytes, tls_verified = false, proxy_protocol = false, &ready)
      handler = @http1_handler
      if handler.nil?
        http2_required(io, "", bytes.start_with?("HEAD ".freeze))
        connection_finished(peer_address)
      else
        handler.call(io, peer_address, scheme, bytes, tls_verified, proxy_protocol, &ready)
      end
    end

    # Ends the sending side, then reads and drops input until the client
    # closes, for at most seconds. A close with unread input resets the
    # connection, and the client or a proxy loses the response.
    # @rbs return: void
    def self.linger(io, seconds)
      io.close_write
      stop = Process.clock_gettime(Process::CLOCK_MONOTONIC) + seconds
      buffer = String.new(encoding: Encoding::BINARY)
      while true
        left = stop - Process.clock_gettime(Process::CLOCK_MONOTONIC)
        break if left <= 0.0

        result = io.read_nonblock(16_384, buffer, exception: false)
        break if result.nil?

        io.wait_readable(left) if result == :wait_readable
      end
    rescue IOError, SystemCallError
      nil
    end

    # Waits up to seconds until the peer has the bytes written to the
    # socket. A close with unread input drops the rest, and after
    # close_read the input can not be drained.
    # @rbs return: void
    def self.wait_sent(io, seconds)
      stop = Process.clock_gettime(Process::CLOCK_MONOTONIC) + seconds
      sleep(0.01) while unsent(io) > 0 && Process.clock_gettime(Process::CLOCK_MONOTONIC) < stop
      nil
    end

    SO_NWRITE = 0x1024
    SIOCOUTQ = 0x5411

    # The bytes in the send queue of the kernel, or 0 where it does not tell.
    # @rbs return: Integer
    def self.unsent(io)
      if RUBY_PLATFORM.include?("darwin")
        io.to_io.getsockopt(Socket::SOL_SOCKET, SO_NWRITE).int
      elsif RUBY_PLATFORM.include?("linux")
        count = [0].pack("i")
        io.to_io.ioctl(SIOCOUTQ, count)
        Integer(count.unpack1("i"))
      else
        0
      end
    rescue IOError, SystemCallError
      0
    end

    # Zero for a Unix socket.
    # @rbs return: Integer
    def self.local_port(address)
      address.ip? ? address.ip_port : 0
    end

    #: (String?, Integer) -> bool
    def self.alpn_mismatch?(alpn, protocol)
      (alpn == "h2" && protocol != 2) || (alpn == "http/1.1" && protocol == 2)
    end

    # The status for a first line that is HTTP/1.x and can not be served,
    # or 2 for other bytes, which the HTTP/2 engine refuses.
    #: (String, Integer) -> Integer
    def self.first_line_status(first, byte)
      i = 0
      i += 1 while i < first.bytesize && first.getbyte(i) >= 0x41 && first.getbyte(i) <= 0x5a
      return 2 if i == 0 || i > 32 || first.getbyte(i) != 0x20
      return 400 if byte >= 0x80

      byte >= 0x20 && byte < 0x7f ? 414 : 2
    end

    # @rbs return: void
    def self.refuse_first_line(io, status, seconds, date)
      io.write_nonblock(
        "HTTP/1.1 #{status} #{status == 414 ? "URI Too Long" : "Bad Request"}\r\ndate: #{date}\r\ncontent-length: 0\r\nconnection: close\r\n\r\n",
        exception: false,
      )
      linger(io, seconds)
    rescue IOError, SystemCallError
      nil
    end

    # Writes the 426 (RFC 9110 15.5.22) and closes the socket. note is
    # one more line of the text. Reports the case to the error hook
    # once.
    # @rbs return: void
    def http2_required(io, note, head = false)
      @counters.count("refused.http1")
      report = false
      @mutex.synchronize do
        report = !@http1_reported
        @http1_reported = true
      end
      error(Error.new("HTTP1-REQUEST", "a client sent an HTTP/1.x request and got a 426: the proxy in front has to speak HTTP/2 to Tana"), "listener") if report
      body = HTTP2_REQUIRED + note
      io.write(
        "HTTP/1.1 426 Upgrade Required\r\ndate: #{date}\r\nupgrade: HTTP/2.0\r\nconnection: Upgrade, close\r\n" \
        "content-type: text/plain\r\ncontent-length: #{body.bytesize}\r\n\r\n#{head ? "" : body}",
      )
      Server.linger(io, @config.linger_timeout)
      io.close
    rescue IOError, SystemCallError
      begin
        io.close
      rescue IOError, SystemCallError
        nil
      end
    end

    # Called by Session after it gave its socket to http1.
    #: (Session) -> void
    def detached(session)
      @mutex.synchronize { @sessions.delete(session.id) }
      nil
    end

    #: (String?) -> String?
    def connection_key(peer)
      peer && BodyBudget.address_key(peer)
    end

    # Called when a connection that detached from Session ends.
    #: (String?) -> void
    def connection_finished(peer)
      @mutex.synchronize do
        @connection_slots.release(connection_key(peer))
        @connections -= 1
      end
      @counters.connection_finished
    end

    #: (Session) -> void
    def ended(session)
      removed = @mutex.synchronize do
        if @sessions.delete(session.id)
          @connection_slots.release(connection_key(session.peer_address))
          @connections -= 1
          true
        else
          false
        end
      end
      @counters.connection_finished if removed
    end

    # Structured snapshot of server, pool, and counter metrics. The
    # `|| 0` keeps a value Integer where Spinel types it Integer?.
    #: () -> Hash[String, Integer]
    def stats
      tunnels = @mutex.synchronize { @tunnels }
      {
        "body_buffered_bytes" => @body_budget.used || 0,
        "body_spooled_bytes" => @spool_budget.used || 0,
        "connections_active" => @counters.connections_active,
        "connections_total" => @counters.connections_total,
        "requests_active" => @counters.requests_active,
        "requests_total" => @counters.requests_total,
        "pool_busy" => @pool.busy,
        "pool_queued" => @pool.queued,
        "pool_spares" => @pool.spares,
        "pool_rejected_total" => @pool.rejected,
        "pool_expired_total" => @pool.expired,
        "max_threads" => @config.max_threads || 0,
        "max_connections" => @config.max_connections || 0,
        "tunnels" => tunnels || 0,
      }
    end

    # The value of the date field, formatted once a second.
    #: () -> String
    def date
      second = Process.clock_gettime(Process::CLOCK_REALTIME, :second)
      stamp = @date_stamp
      return stamp.text if stamp.second == second

      @mutex.synchronize do
        stamp = @date_stamp
        if stamp.second != second
          stamp = DateStamp.new(second, Time.at(second).utc.strftime("%a, %d %b %Y %H:%M:%S GMT").freeze)
          @date_stamp = stamp
        end
        stamp.text
      end
    end

    # The address of the client: the peer address, or the address a
    # trusted proxy wrote.
    #: (String?, Fields, ?bool, ?bool) -> String?
    def client_address(peer_address, fields, tls_verified = false, proxy_protocol = false)
      proxy = @config.proxy
      proxy ? proxy.client_address(peer_address, fields, tls_verified, proxy_protocol) : peer_address
    end

    # Populates request remote_address, hop_scheme, and forwarded_host
    # from the configured proxy trust (or direct connection metadata).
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

    #: () { (Session) -> void } -> void
    def each_session
      sessions = @mutex.synchronize { @sessions.values }
      sessions.each { |session| yield session }
    end

    #: (StandardError, String) -> void
    def error(error, context)
      handler = @config.error_handler
      if handler
        begin
          handler.call(error, context)
        rescue SystemExit, SignalException
          raise
        rescue Exception
          nil
        end
      else
        $stderr.write("tana: #{RequestLog.escape_log_line(context)}: #{error.class}: #{RequestLog.escape_log_line(error.message)}\n")
      end
    end
  end
end
