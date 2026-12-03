require "rackup/handler"
require "tana"
require "tana/rack"
require "tana/server"
require "tana/server/access_log"
require "tana/server/app_stack"
require "tana/server/lifecycle"

module Rackup
  module Handler
    # Rackup handler for Tana (`rackup -s tana`, `rails server -u tana`).
    module Tana
      DEFAULT_HOST = "127.0.0.1".freeze
      DEFAULT_PORT = 9292

      def self.run(app, **options)
        ::Tana.load_config(options[:Config])
        config = ::Tana.config.dup
        apply_options(config, options)
        adapter = ::Tana::Rack::Adapter.new(app)
        reactor = options.key?(:Reactor) ? truthy?(options[:Reactor]) : config.reactor
        workers = options.key?(:Workers) ? options[:Workers].to_i : config.workers
        http1, http1_ws = resolve_http1(config, options)
        ::Tana::Server::Metrics.warn_proxy(config)

        if workers > 1
          require "tana/server/cluster"
          after_fork = lambda do |slot|
            config.access_log = true if truthy?(options[:AccessLog])
            config.after_fork&.call(slot)
          end
          cluster = ::Tana::Server::Cluster.new(
            workers: workers,
            app: adapter,
            config: config,
            reactor: reactor,
            http1: http1,
            http1_websocket: http1_ws,
            preload: true,
            after_fork: after_fork,
            notify_socket: ENV["NOTIFY_SOCKET"],
            watchdog_usec: ENV["WATCHDOG_USEC"].to_i,
            access_log_io: $stderr,
          )
          bind_listener(cluster, options, true, config.protocol)
          $stderr.write(boot_summary(reactor, workers, config.max_threads))
          @lifecycle = cluster
          yield cluster if block_given?
          begin
            cluster.run(trap: options.fetch(:Trap, true))
          ensure
            @lifecycle = nil
          end
          return
        end

        target = truthy?(options[:AccessLog]) ? true : config.access_log
        config.access_log_format = :json if config.access_log == :json
        log, owned_log = ::Tana::Server::AccessLog.build(target, default_io: $stderr)
        config.access_log = log

        wrapped = ::Tana::Server::AppStack.wrap(adapter, config)
        server =
          if reactor
            require "tana/server/reactor"
            ::Tana::Server::Reactor.new(wrapped, config)
          else
            ::Tana::Server.new(wrapped, config)
          end
        adapter.on_error = ->(error, context) { server.error(error, context) }
        adapter.on_event = ->(name) { server.counters.count(name) }
        unless reactor
          if http1
            require "tana/server/http1"
            ::Tana::Server::HTTP1.enable(server)
          elsif http1_ws
            require "tana/server/upgrade"
            ::Tana::Server::Upgrade.enable(server)
          end
        end

        bind_listener(server, options, reactor, config.protocol)
        $stderr.write(boot_summary(reactor, 1, config.max_threads))

        lifecycle = ::Tana::Server::Lifecycle.new(
          server,
          notify_socket: ENV["NOTIFY_SOCKET"],
          watchdog_usec: ENV["WATCHDOG_USEC"].to_i,
        )
        @lifecycle = lifecycle
        yield server if block_given?
        begin
          lifecycle.run(trap: options.fetch(:Trap, true))
        ensure
          @lifecycle = nil
          log.close if owned_log
        end
      end

      def self.shutdown
        @lifecycle&.stop
      end

      def self.valid_options
        {
          "Host=HOST" => "Hostname to listen on (default: #{DEFAULT_HOST})",
          "Port=PORT" => "Port to listen on (default: #{DEFAULT_PORT})",
          "Unix=PATH" => "UNIX socket path to listen on instead of TCP",
          "Threads=COUNT" => "Maximum worker threads (default: #{::Tana::Server::Config.new.max_threads})",
          "Workers=COUNT" => "Number of worker processes to fork (default: 1)",
          "Config=PATH" => "Ruby config file to load (default: config/tana.rb if present)",
          "HealthPath=PATH" => "Path answered on the reader thread for health checks",
          "Http1=BOOL" => "Accept HTTP/1.1 requests and WebSocket upgrades (default: true)",
          "Http1Websocket=BOOL" => "Accept HTTP/1.1 WebSocket upgrades only",
          "Reactor=BOOL" => "Run the single-threaded CRuby Fiber reactor (HTTP/2, HTTP/1.1 and WebSockets)",
          "TlsCert=PEM" => "PEM certificate (and chain) file for TLS 1.3 with ALPN h2",
          "TlsKey=PEM" => "PEM private key file for TLS",
          "ProxyProtocol=BOOL" => "Read PROXY protocol v2 header before TLS handshake",
          "AccessLog=BOOL" => "Write one access log line per request to stderr",
        }
      end

      def self.apply_options(config, options)
        if options[:Threads]
          threads = options[:Threads].to_s.split(":").last.to_i
          config.max_threads = threads if threads > 0
        end
        config.health_path = options[:HealthPath] if options[:HealthPath]
      end
      private_class_method :apply_options

      def self.bind_listener(server, options, reactor = false, protocol = nil)
        tls = options[:TlsCert] && options[:TlsKey]
        if !tls && (options[:TlsCert] || options[:TlsKey])
          raise ArgumentError, "TlsCert and TlsKey must be supplied together"
        end
        proxy = truthy?(options[:ProxyProtocol])
        raise ArgumentError, "ProxyProtocol requires TLS" if proxy && !tls
        raise ArgumentError, "TLS requires a TCP listener" if tls && options[:Unix]

        if options[:Unix]
          server.listen_unix(options[:Unix])
          return
        end

        host = (options[:Host] || DEFAULT_HOST).to_s
        host = host[1...-1] if host.start_with?("[") && host.end_with?("]")
        port = (options[:Port] || DEFAULT_PORT).to_i
        if tls
          require "tana/server/tls"
          context = ::Tana::Server::TLS.context(File.read(options[:TlsCert]), File.read(options[:TlsKey]), protocol: protocol)
          if reactor
            server.listen_tls(host, port, context, proxy_protocol: proxy)
          else
            ::Tana::Server::TLS.listen(server, host, port, context, proxy_protocol: proxy)
          end
        else
          server.listen_tcp(host, port)
        end
      end
      private_class_method :bind_listener

      # The Http1 and Http1Websocket options override config.protocol,
      # which is cleared so the server applies the mode defaults with
      # them.
      def self.resolve_http1(config, options)
        if options.key?(:Http1)
          http1 = truthy?(options[:Http1])
          config.protocol = http1 ? :both : (truthy?(options[:Http1Websocket]) ? :h1_websocket : :h2)
          [http1, !http1 && truthy?(options[:Http1Websocket])]
        elsif options.key?(:Http1Websocket)
          config.protocol = nil
          [false, truthy?(options[:Http1Websocket])]
        elsif config.protocol
          [config.http1, config.http1_websocket]
        elsif config.http1_websocket && !config.http1
          [false, true]
        else
          [true, false]
        end
      end
      private_class_method :resolve_http1

      def self.boot_summary(reactor, workers, max_threads)
        if reactor
          workers > 1 ? "tana: mode=reactor workers=#{workers}\n" : "tana: mode=reactor\n"
        elsif workers > 1
          "tana: mode=threaded workers=#{workers} threads=#{max_threads}\n"
        else
          "tana: mode=threaded threads=#{max_threads}\n"
        end
      end
      private_class_method :boot_summary

      def self.truthy?(value)
        value == true || value == "true" || value == "1"
      end
      private_class_method :truthy?
    end

    register(:tana, Tana)
  end
end
