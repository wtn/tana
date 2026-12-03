module Tana
  class Server
    # The settings of a server. Each setting is a plain attribute.
    class Config
      # The default error handler: writes one line to standard error.
      DEFAULT_ERROR_HANDLER = lambda do |error, context|
        $stderr.write("tana: #{context}: #{error.class}: #{error.message}\n")
      end

      # Engine settings (see Tana::HTTP2::Connection).
      attr_accessor :max_concurrent_streams #: Integer
      attr_accessor :initial_window_size #: Integer
      attr_accessor :connection_window_size #: Integer
      attr_accessor :max_header_list_size #: Integer
      # Request body bytes held in memory before the app is called. A
      # body that ends within the limit reaches the app whole.
      attr_accessor :body_buffer_limit #: Integer
      # The most request body bytes of one request. A larger body gets a
      # 413 (LIMIT-BODY). A tunnel has no limit.
      attr_accessor :max_body_size #: Integer
      # The count of requests that run the app at once, over the
      # connections of the server.
      attr_accessor :max_threads #: Integer
      # The Thread#priority of a thread while it runs the app, -3 to 0.
      # CRuby halves the timeslice of a thread for each step below 0, so
      # a thread that runs Ruby code for long gives way to the reader of
      # another request sooner: 12.5 ms at -3 with the default timeslice
      # of 100 ms.
      attr_accessor :app_priority #: Integer
      # Requests that wait for an app thread, and the seconds a request
      # waits before it is refused.
      attr_accessor :max_queue #: Integer
      # The most open connections at one time across the listeners, or 0
      # for no limit. A connection above the limit is closed.
      attr_accessor :max_connections #: Integer
      # The most extended CONNECT requests (WebSockets) that run at one
      # time. Each runs on a thread of its own, outside the pool.
      attr_accessor :max_tunnels #: Integer
      # The retry-after value in seconds of the 503 for a tunnel above
      # the limit, or 0 for no retry-after field.
      attr_accessor :tunnel_retry_after #: Integer
      # Seconds with no bytes from the peer of a WebSocket before a Ping
      # is sent, below the tunnel timeout of the proxy (timeout tunnel
      # of HAProxy). 0 for no Ping.
      attr_accessor :tunnel_idle_timeout #: Float
      # Seconds to wait for bytes after that Ping.
      attr_accessor :tunnel_pong_timeout #: Float
      # Seconds a close waits for the Close frame of the peer.
      attr_accessor :tunnel_close_timeout #: Float
      # The most bytes that Tana::WebSocket::Connection#enqueue holds
      # for a peer that does not read, before the connection is closed
      # as a slow consumer.
      attr_accessor :tunnel_max_pending_bytes #: Integer
      attr_accessor :queue_timeout #: Float
      # Seconds after which a running request counts as stuck. The
      # health path answers 503 while a request is stuck.
      attr_accessor :stuck_after #: Float
      # Seconds for the client preface and the first SETTINGS frame.
      attr_accessor :preface_timeout #: Float
      # The most TLS handshakes in progress at one time on a TLS
      # listener. A connection above the count is closed.
      attr_accessor :max_handshakes #: Integer
      # Concurrent handshakes from one TCP peer, or 0 to disable.
      attr_accessor :max_handshakes_per_address #: Integer
      # Seconds a connection with no open stream stays open. Longer than
      # the idle timeout of the proxy in front.
      attr_accessor :idle_timeout #: Float
      # Seconds with no input, on a connection with an open stream,
      # before a PING, and seconds to wait for input after the PING.
      attr_accessor :ping_interval #: Float
      attr_accessor :ping_timeout #: Float
      # The lowest rate of an unfinished request body, in bytes per
      # second over body_rate_period seconds. 0 turns the check off.
      attr_accessor :min_body_rate #: Integer
      attr_accessor :body_rate_period #: Float
      # The path the server answers without the app, or nil.
      attr_accessor :health_path #: String?
      # The path the server answers with Prometheus/JSON metrics, or nil.
      attr_accessor :metrics_path #: String?
      # Seconds between the two GOAWAY frames of a drain, and seconds to
      # wait for the open requests after the second.
      attr_accessor :goaway_delay #: Float
      attr_accessor :drain_timeout #: Float
      # An object with log(line) for one line per request, or nil.
      attr_accessor :access_log
      # Format of access_log lines: :logfmt (default) or :json.
      attr_accessor :access_log_format #: Symbol
      # Whether access logs include query strings (false logs path only).
      attr_accessor :access_log_query #: bool
      # Seconds a write waits for send window before the stream is reset.
      attr_accessor :write_timeout #: Float
      # Output bytes of a connection above which app threads wait for
      # the writer.
      attr_accessor :output_high_water #: Integer
      # Output bytes one stream may buffer in the engine before waiting
      # for the writer, independent of the HTTP/2 send window. 0 turns
      # the per-stream budget off.
      attr_accessor :stream_output_budget #: Integer
      # The send buffer of an accepted socket in bytes (SO_SNDBUF), or 0
      # for the default of the system. A response within the buffer is
      # written with one call.
      attr_accessor :send_buffer_size #: Integer
      # Seconds a connection stays open after a GOAWAY for a connection
      # error, so the peer reads the GOAWAY.
      attr_accessor :linger_timeout #: Float
      # The proxy trust of the listeners, or nil.
      attr_accessor :proxy #: Proxy?
      # An object with call(error, context) for an error outside the
      # response of an app. context is a String.
      attr_accessor :error_handler
      # Optional callbacks invoked by Tana::Server::Cluster before forking
      # workers (call()) and inside each worker after fork (call(index)).
      attr_accessor :before_fork
      attr_accessor :after_fork
      # CRuby deployment defaults used by `tana serve` and Rackup::Handler::Tana.
      attr_accessor :reactor #: bool
      attr_accessor :workers #: Integer
      attr_accessor :preload #: bool
      attr_accessor :http1 #: bool
      attr_accessor :http1_websocket #: bool
      # Graceful worker recycling limits for Tana::Server::Cluster.
      # 0 disables each check.
      attr_accessor :worker_max_requests #: Integer
      attr_accessor :worker_max_rss_mb #: Integer
      # Opt-in on-the-fly gzip compression for buffered dynamic responses.
      attr_accessor :compress #: bool
      attr_accessor :compress_min_size #: Integer
      # Opt-in static public directory serving, X-Sendfile, and bounded
      # in-memory asset caching.
      attr_accessor :public_dir #: String?
      attr_accessor :x_sendfile #: bool
      attr_accessor :x_sendfile_root #: String?
      attr_accessor :asset_cache_bytes #: Integer
      # Worker slot index inside Tana::Server::Cluster (-1 outside cluster).
      attr_accessor :worker_id #: Integer

      #: () -> void
      def initialize
        @max_concurrent_streams = 100
        @initial_window_size = 1_048_576
        @connection_window_size = 4_194_304
        @max_header_list_size = 65_536
        @body_buffer_limit = 1_048_576
        @max_body_size = 104_857_600
        @max_threads = 16
        @app_priority = -3
        @max_queue = 64
        @max_connections = 4096
        @max_tunnels = 1024
        @tunnel_retry_after = 0
        @tunnel_idle_timeout = 30.0
        @tunnel_pong_timeout = 10.0
        @tunnel_close_timeout = 5.0
        @tunnel_max_pending_bytes = 1_048_576
        @queue_timeout = 5.0
        @stuck_after = 60.0
        @preface_timeout = 10.0
        @max_handshakes = 256
        @max_handshakes_per_address = 32
        @idle_timeout = 90.0
        @ping_interval = 30.0
        @ping_timeout = 10.0
        @min_body_rate = 1024
        @body_rate_period = 10.0
        @health_path = nil
        @metrics_path = nil
        @goaway_delay = 1.0
        @drain_timeout = 30.0
        @access_log = nil
        @access_log_format = :logfmt
        @access_log_query = true
        @write_timeout = 30.0
        @output_high_water = 1_048_576
        @stream_output_budget = 262_144
        @send_buffer_size = 262_144
        @linger_timeout = 1.0
        @proxy = nil
        @error_handler = DEFAULT_ERROR_HANDLER
        @before_fork = nil
        @after_fork = nil
        @reactor = false
        @workers = 1
        @preload = false
        @http1 = false
        @http1_websocket = false
        @worker_max_requests = 0
        @worker_max_rss_mb = 0
        @compress = false
        @compress_min_size = 1024
        @public_dir = nil
        @x_sendfile = false
        @x_sendfile_root = nil
        @asset_cache_bytes = 0
        @worker_id = -1
      end
    end
  end
end
