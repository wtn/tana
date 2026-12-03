require "socket"
require "tana/fields"
require "tana/server/config"
require "tana/server/counters"
require "tana/server/listener"
require "tana/server/pool"
require "tana/server/proxy"
require "tana/server/request_log"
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
      @pool = Pool.new(config.max_threads, config.max_queue, config.queue_timeout, config.stuck_after)
      @pool.app_priority = config.app_priority
      @counters = Counters.new
      @mutex = Mutex.new
      @listeners = []
      @sessions = []
      @connections = 0
      @next_id = 0
      @tunnels = 0
      @date_stamp = DateStamp.new(0, "".freeze)
      @stopping = false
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

    #: (String) -> void
    def listen_unix(path)
      @listeners << Listener.new(self, UNIXServer.new(path), true)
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

    # Stops the listeners, sends the final GOAWAY on each connection and
    # waits up to timeout seconds for the open requests. Then closes the
    # connections.
    #: (?Float) -> void
    def stop(timeout = 5.0)
      @mutex.synchronize { @stopping = true }
      @listeners.each { |listener| listener.stop }
      handler = @http1_handler
      handler.stop unless handler.nil?
      each_session { |session| session.drain }
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + timeout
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
    #: () -> bool
    def tunnel_started
      started = false
      @mutex.synchronize do
        if @tunnels < @config.max_tunnels
          @tunnels += 1
          started = true
        end
      end
      started
    end

    #: () -> void
    def tunnel_finished
      @mutex.synchronize { @tunnels -= 1 }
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
    def accepted(io, peer_address, scheme = Request::HTTP, tls_verified = false)
      session = nil
      @mutex.synchronize do
        limit = @config.max_connections
        if limit <= 0 || @connections < limit
          @connections += 1
          @next_id += 1
          session = Session.new(io, self, peer_address, @next_id, scheme, tls_verified)
          @sessions << session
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
    # call(io, peer_address, scheme, bytes) and stop, or nil.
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
    def http1(io, peer_address, scheme, bytes, tls_verified = false)
      handler = @http1_handler
      if handler.nil?
        http2_required(io, "", bytes.start_with?("HEAD ".freeze))
        connection_finished
      else
        handler.call(io, peer_address, scheme, bytes, tls_verified)
      end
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
      @mutex.synchronize { @sessions.delete(session) }
      nil
    end

    # Called when a connection that detached from Session ends.
    #: () -> void
    def connection_finished
      @mutex.synchronize { @connections -= 1 }
      @counters.connection_finished
    end

    #: (Session) -> void
    def ended(session)
      removed = @mutex.synchronize do
        if @sessions.delete(session)
          @connections -= 1
          true
        else
          false
        end
      end
      @counters.connection_finished if removed
    end

    # Structured snapshot of server, pool, and counter metrics.
    #: () -> Hash[String, Integer]
    def stats
      tunnels = @mutex.synchronize { @tunnels }
      {
        "connections_active" => @counters.connections_active,
        "connections_total" => @counters.connections_total,
        "requests_active" => @counters.requests_active,
        "requests_total" => @counters.requests_total,
        "pool_busy" => @pool.busy,
        "pool_queued" => @pool.queued,
        "pool_spares" => @pool.spares,
        "max_threads" => @config.max_threads,
        "max_connections" => @config.max_connections,
        "tunnels" => tunnels,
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
    #: (String?, Fields, ?bool) -> String?
    def client_address(peer_address, fields, tls_verified = false)
      proxy = @config.proxy
      proxy ? proxy.client_address(peer_address, fields, tls_verified) : peer_address
    end

    # Populates request remote_address, hop_scheme, and forwarded_host
    # from the configured proxy trust (or direct connection metadata).
    #: (Request, String?, Fields, String, ?bool) -> void
    def apply_proxy(request, peer_address, fields, scheme, tls_verified = false)
      proxy = @config.proxy
      if proxy
        proxy.apply(request, peer_address, fields, scheme, tls_verified)
      else
        request.remote_address = peer_address
        request.hop_scheme = scheme
      end
    end

    #: () { (Session) -> void } -> void
    def each_session
      sessions = @mutex.synchronize { @sessions.dup }
      sessions.each { |session| yield session }
    end

    #: (StandardError, String) -> void
    def error(error, context)
      handler = @config.error_handler
      if handler
        handler.call(error, context)
      else
        $stderr.write("tana: #{context}: #{error.class}: #{error.message}\n")
      end
    end
  end
end
