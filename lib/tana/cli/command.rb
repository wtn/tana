require "rbconfig"
require "tana/server/access_log"
require "tana/cli/health"
require "tana/cli/launch"
require "tana/cli/tune"
require "tana/server/app_stack"
require "tana/server/control"
require "tana/server/deploy"
require "tana/server/lifecycle"
require "tana/server/proxy"
require "tana/server/socket_activation"

module Tana
  module CLI
    # The `tana` command: `tana serve` and `tana health`.
    module Command
      USAGE = <<~TEXT.freeze
        usage: tana serve FILE [--listen ADDRESS]... [--unix PATH] [--port PORT [--host HOST]]
                               [--reuse-port] [--http1 | --http1-websocket] [--reactor]
                               [--workers COUNT] [--preload] [--config PATH]
                               [--worker-max-requests COUNT] [--worker-max-rss-mb MB]
                               [--trust-proxy ADDRESS]... [--proxy-header NAME]
                               [--threads COUNT] [--tls-cert PEM --tls-key PEM
                                 [--tls-client-ca PEM] [--tls-client-cert PEM] [--proxy-protocol]
                               [--redirect-http PORT]] [--pidfile PATH] [--control-unix PATH]
                               [--health-path PATH] [--metrics-path PATH] [--compress]
                               [--public DIR] [--x-sendfile] [--x-sendfile-root DIR] [--asset-cache-mb MB]
                               [--timeslice MS] [--access-log] [--access-log-format logfmt|json]
                               [--access-log-no-query] [--notify-file PATH] [--lint]
               tana health (--unix PATH | --port PORT [--host HOST] [--tls [--tls-ca PEM] [--tls-sni HOST] [--tls-insecure]]) [--path PATH] [--timeout SECONDS]
               tana tune FILE [--path PATH]... [--header "NAME: VALUE"]...
                              [--concurrency COUNT] [--duration SECONDS] [--http1]
                              [--max-workers COUNT] [--max-rss-mb MB]
                              [--write PATH] [--lint]
               tana ctl --unix PATH (status | stats | restart | reload | threads | stop)

        serve   loads FILE, which sets Tana.app to an object with
                call(request, response), and serves the app over cleartext
                HTTP/2 until SIGTERM or SIGINT. --listen adds a listener and
                may be repeated: unix:PATH for a UNIX socket, HOST:PORT for
                TCP, [ADDRESS]:PORT for an IPv6 address. --unix PATH is
                --listen unix:PATH, and --port with --host is one more TCP
                listener. With none of them the listener is 127.0.0.1:9292. FILE may change Tana.config. Ruby is started
                with RUBY_THREAD_TIMESLICE=10 when the variable is unset;
                --timeslice sets another value, and --timeslice 0 leaves the
                variable alone. A FILE that ends in .ru is a Rack config file
                (config.ru): the Rack app runs through Tana::Rack::Adapter and
                needs the rack gem, and --lint wraps the app in Rack::Lint.
                --http1 makes the listeners serve HTTP/1.1 (keep-alive,
                Content-Length, chunked coding and WebSocket upgrades) alongside
                HTTP/2 on the same socket.
                --reactor runs the single-threaded CRuby Fiber reactor, serving
                HTTP/2, HTTP/1.1 and WebSockets on the same socket with one
                fiber per connection/stream.
                --workers COUNT forks COUNT worker processes sharing the
                listening sockets, with crash supervision and SIGUSR1 rolling
                restarts. --preload loads FILE in the supervisor before forking.
                --config PATH loads a Ruby configuration file (otherwise
                config/tana.rb is loaded automatically if present).
                --http1-websocket makes the listeners take a WebSocket
                upgrade over HTTP/1.1 as well, for a proxy that does not
                relay a WebSocket over HTTP/2 (nginx, Caddy). Another
                HTTP/1.x request gets a 426 that says the server speaks
                HTTP/2, with or without the option.
                --tls-cert and --tls-key make each TCP listener an HTTP/2
                listener over TLS 1.3 with ALPN h2, and a UNIX socket
                listener stays cleartext: the first file has the
                certificate of the server and then its chain, and the second
                the private key. --tls-client-ca requires a client certificate
                signed by a CA in PEM; --tls-client-cert pins one or more
                client public certificates in PEM (alone or with
                --tls-client-ca). --proxy-protocol reads a PROXY protocol v2
                header before the TLS handshake on each TLS listener.
                --trust-proxy names a trusted proxy and may be repeated: an
                IP address or CIDR prefix (127.0.0.1, 10.0.0.0/8, ::1), unix
                to trust peers on UNIX socket listeners, or tls to trust peers
                authenticated by --tls-client-ca or --tls-client-cert.
                --proxy-header selects forwarded (the default) or
                x-forwarded-for.
        health  makes one HTTP/2 request to the health path of a running
                server and exits 0 for status 200, else 1.
        tune    benchmarks FILE across thread-pool, fiber reactor, and
                cluster configs on a local UNIX socket and prints a
                recommended config/tana.rb snippet.
        ctl     sends a control command over --control-unix PATH.
      TEXT

      TIMESLICE = "RUBY_THREAD_TIMESLICE".freeze
      LISTEN = "--listen".freeze
      HTTP1 = "--http1".freeze
      HTTP1_WEBSOCKET = "--http1-websocket".freeze
      REACTOR = "--reactor".freeze
      PRELOAD = "--preload".freeze
      TRUST_PROXY = "--trust-proxy".freeze
      PROXY_HEADER = "--proxy-header".freeze
      PROXY_PROTOCOL = "--proxy-protocol".freeze
      REUSE_PORT = "--reuse-port".freeze
      COMPRESS = "--compress".freeze
      X_SENDFILE = "--x-sendfile".freeze
      ACCESS_LOG_NO_QUERY = "--access-log-no-query".freeze
      PATH_OPT = "--path".freeze
      HEADER_OPT = "--header".freeze
      TLS_FLAG = "--tls".freeze
      TLS_INSECURE = "--tls-insecure".freeze

      # Runs the command and returns the exit status. script is the
      # path of the tana executable, for the start with the timeslice.
      #: (Array[String], String) -> Integer
      def self.run(arguments, script)
        arguments = arguments.dup
        command = arguments.shift
        file = (command == "serve" || command == "tune") ? arguments.shift : nil
        ctl_action = nil
        if command == "ctl" && !arguments.empty? && !arguments.last.start_with?("--")
          ctl_action = arguments.pop
        end
        options = parse(arguments)
        if options.nil? || ((command == "serve" || command == "tune") && (file.nil? || file.start_with?("--")))
          $stderr.write(USAGE)
          return 2
        end

        case command
        when "serve" then serve(file, options, script)
        when "health" then health(options)
        when "tune" then tune(file, options)
        when "ctl" then ctl(options, ctl_action)
        else
          $stderr.write(USAGE)
          2
        end
      end

      # The options as a Hash from name to value, or nil for a wrong
      # option. --access-log takes no value.
      #: (Array[String]) -> Hash[String, String]?
      def self.parse(arguments)
        options = {}
        until arguments.empty?
          name = arguments.shift
          return nil unless name.start_with?("--")

          if name == "--access-log" || name == "--lint" || name == HTTP1 || name == HTTP1_WEBSOCKET ||
             name == REACTOR || name == PRELOAD || name == PROXY_PROTOCOL || name == REUSE_PORT ||
             name == COMPRESS || name == X_SENDFILE || name == ACCESS_LOG_NO_QUERY ||
             name == TLS_FLAG || name == TLS_INSECURE
            options[name] = "true"
          else
            value = arguments.shift
            return nil if value.nil?

            # --listen, --trust-proxy, --path and --header may be repeated:
            # their values are joined by newlines.
            previous = (name == LISTEN || name == TRUST_PROXY || name == PATH_OPT || name == HEADER_OPT) ? options[name] : nil
            options[name] = previous ? "#{previous}\n#{value}" : value
          end
        end
        options
      end

      # The listeners of `tana serve` as [path] for a UNIX socket,
      # [host, port] for TCP, or ["fd", fd, ""] for an inherited file
      # descriptor, or nil with a message on standard error for a
      # --listen value that is none of them.
      #: (Hash[String, String], ?Hash[String, String]) -> Array[Array[String]]?
      def self.listeners(options, env = ENV)
        listeners = addresses(options, LISTEN)
        return nil if listeners.nil?

        listeners << [options["--unix"]] if options["--unix"]
        if options["--port"] || options["--host"]
          listeners << [host(options), options["--port"] || default_port(env)]
        elsif listeners.empty?
          activated = Server::SocketActivation.fds(env)
          if activated.empty?
            listeners << [host(options), default_port(env)]
          else
            activated.each { |fd| listeners << ["fd", fd.to_s, ""] }
          end
        end
        listeners
      end

      #: (?Hash[String, String]) -> String
      def self.default_port(env = ENV)
        env_port = env["PORT"]
        env_port && valid_port?(env_port) ? env_port : "9292"
      end

      # The values of a repeatable address option, in the form of
      # listeners.
      #: (Hash[String, String], String) -> Array[Array[String]]?
      def self.addresses(options, name)
        listeners = []
        (options[name] || "").split("\n").each do |value|
          if value.start_with?("unix:") && value.bytesize > 5
            listeners << [value.delete_prefix("unix:")]
            next
          end
          if value.start_with?("fd://")
            fd_text = value.delete_prefix("fd://")
            if valid_fd?(fd_text)
              listeners << ["fd", fd_text, ""]
              next
            end
            $stderr.write("tana: #{name} takes unix:PATH, fd://N, HOST:PORT or [ADDRESS]:PORT, and #{value.inspect} is none of them\n")
            return nil
          end
          colon = value.rindex(":")
          host = colon ? value[0, colon] : ""
          port = colon ? value[(colon + 1)..] : ""
          host = host[1, host.length - 2] if host.start_with?("[") && host.end_with?("]")
          unless !host.empty? && !host.include?("[") && valid_port?(port)
            $stderr.write("tana: #{name} takes unix:PATH, fd://N, HOST:PORT or [ADDRESS]:PORT, and #{value.inspect} is none of them\n")
            return nil
          end
          listeners << [host, port]
        end
        listeners
      end

      #: (String) -> bool
      def self.valid_fd?(text)
        return false if text.empty? || text.bytesize > 10

        text.each_byte do |byte|
          return false if byte < 48 || byte > 57
        end
        true
      end

      #: (String) -> bool
      def self.valid_port?(port)
        return false if port.empty? || port.bytesize > 5

        port.each_byte do |byte|
          return false if byte < 48 || byte > 57
        end
        port.to_i <= 65_535
      end

      # The --host value, 127.0.0.1 with none. An IPv6 address is taken
      # bare (::1) and in brackets ([::1]).
      #: (Hash[String, String]) -> String
      def self.host(options)
        host = options["--host"] || "127.0.0.1"
        host.start_with?("[") && host.end_with?("]") ? host[1, host.length - 2] : host
      end

      # The Server::Proxy from --trust-proxy and --proxy-header, or nil
      # when neither is set. Returns :invalid (writing to standard error)
      # when an option is invalid.
      def self.proxy(options)
        raw = options[TRUST_PROXY]
        header = options[PROXY_HEADER]
        if raw.nil?
          return nil if header.nil?

          $stderr.write("tana: #{PROXY_HEADER} requires #{TRUST_PROXY}\n")
          return :invalid
        end
        field =
          case (header || "forwarded").downcase
          when "forwarded" then Server::Proxy::FORWARDED
          when "x-forwarded-for" then Server::Proxy::X_FORWARDED_FOR
          else
            $stderr.write("tana: #{PROXY_HEADER} takes forwarded or x-forwarded-for, and #{header.inspect} is neither\n")
            return :invalid
          end
        addresses = []
        unix = false
        tls = false
        raw.split("\n").each do |entry|
          if entry == "unix"
            unix = true
          elsif entry == "tls"
            tls = true
          else
            addresses << entry
          end
        end
        Server::Proxy.new(field, addresses, unix: unix, tls: tls)
      rescue Error => e
        $stderr.write("tana: #{TRUST_PROXY}: #{e.message}\n")
        :invalid
      end

      #: (String, Hash[String, String], String) -> Integer
      def self.serve(file, options, script)
        listeners = listeners(options)
        return 2 if listeners.nil?

        trusted_proxy = proxy(options)
        return 2 if trusted_proxy == :invalid

        # The TLS options need both files and a TCP or FD listener.
        has_client_auth = options.key?("--tls-client-ca") || options.key?("--tls-client-cert")
        if options.key?("--tls-cert") != options.key?("--tls-key") ||
           (options.key?("--tls-cert") && listeners.none? { |listener| listener.length >= 2 }) ||
           (options.key?(PROXY_PROTOCOL) && !options.key?("--tls-cert")) ||
           (options.key?("--redirect-http") && !options.key?("--tls-cert")) ||
           (has_client_auth && !options.key?("--tls-cert")) ||
           (trusted_proxy&.tls? && !has_client_auth)
          $stderr.write(USAGE)
          return 2
        end
        begin
          Tana.load_config(options["--config"])
        rescue LoadError, SystemCallError, ArgumentError => e
          $stderr.write("tana: config: #{e.message}\n")
          return 1
        end
        workers = resolve_workers(Tana.config, options, ENV)
        if workers < 1
          $stderr.write("tana: --workers must be >= 1\n")
          return 2
        end
        reactor = options.key?(REACTOR) || Tana.config.reactor
        timeslice = (options["--timeslice"] || "10").to_i
        if !reactor && timeslice > 0 && ENV[TIMESLICE].nil?
          # Ruby reads the variable once, when it starts. RUBYLIB keeps
          # this copy of the library on the load path.
          library = File.expand_path("../..", __dir__)
          paths = [library, ENV["RUBYLIB"]].compact.join(File::PATH_SEPARATOR)
          arguments = options.flat_map do |name, value|
            next [name] if name == "--access-log" || name == "--lint" || name == HTTP1 || name == HTTP1_WEBSOCKET ||
                           name == REACTOR || name == PRELOAD || name == PROXY_PROTOCOL || name == REUSE_PORT ||
                           name == COMPRESS || name == X_SENDFILE || name == ACCESS_LOG_NO_QUERY ||
                           name == TLS_FLAG || name == TLS_INSECURE

            (name == LISTEN || name == TRUST_PROXY) ? value.split("\n").flat_map { |one| [name, one] } : [name, value]
          end
          exec({ TIMESLICE => timeslice.to_s, "RUBYLIB" => paths }, RbConfig.ruby, script, "serve", file, *arguments)
        end

        if workers > 1
          return serve_cluster(file, options, listeners, trusted_proxy, workers, script: script)
        end

        app = load_app(file, options)
        return 1 if app.nil?

        config = configure_app(Tana.config, options, trusted_proxy)
        reactor = options.key?(REACTOR) || config.reactor
        workers = resolve_workers(config, options, ENV)
        if workers < 1
          $stderr.write("tana: --workers must be >= 1\n")
          return 2
        end
        if workers > 1
          return serve_cluster(file, options, listeners, trusted_proxy, workers, preloaded_app: app, script: script)
        end

        target = options["--access-log"] ? true : config.access_log
        config.access_log_format = :json if config.access_log == :json
        log, owned_log = Server::AccessLog.build(target, default_io: $stdout)
        config.access_log = log
        raw_app = app
        app = wrap_app(raw_app, config)
        server =
          if reactor
            require "tana/server/reactor"
            Server::Reactor.new(app, config)
          else
            Server.new(app, config)
          end
        raw_app.on_error = ->(error, context) { server.error(error, context) } if raw_app.respond_to?(:on_error=)
        context = tls_context(options)
        return 1 if context == :invalid
        reuse_port = options.key?(REUSE_PORT)
        tls_port = nil
        listeners.each do |listener|
          if listener.length == 1
            server.listen_unix(listener[0])
            $stderr.write("tana: listening on #{listener[0]}\n")
          elsif listener.length == 3
            fd = listener[1].to_i
            if context
              if reactor
                port = server.listen_fd(fd, tls_context: context, proxy_protocol: options.key?(PROXY_PROTOCOL))
              else
                port = Server::SocketActivation.listen_tls_fd(server, fd, context, proxy_protocol: options.key?(PROXY_PROTOCOL))
              end
              tls_port ||= port if port > 0
            else
              server.listen_fd(fd)
            end
            $stderr.write("tana: listening on fd://#{fd}#{" with TLS" if context}\n")
          else
            host = listener[0]
            port =
              if context
                if reactor
                  server.listen_tls(host, listener[1].to_i, context, proxy_protocol: options.key?(PROXY_PROTOCOL), reuse_port: reuse_port)
                elsif reuse_port
                  Server::SocketActivation.listen_tls(server, host, listener[1].to_i, context, proxy_protocol: options.key?(PROXY_PROTOCOL), reuse_port: true)
                else
                  Server::TLS.listen(server, host, listener[1].to_i, context, proxy_protocol: options.key?(PROXY_PROTOCOL))
                end
              elsif reuse_port
                Server::SocketActivation.listen_tcp(server, host, listener[1].to_i, reuse_port: true)
              else
                server.listen_tcp(host, listener[1].to_i)
              end
            tls_port ||= port if context
            $stderr.write("tana: listening on #{host.include?(":") ? "[#{host}]" : host}:#{port}#{" with TLS" if context}\n")
          end
        rescue SystemCallError, SocketError => e
          $stderr.write("tana: cannot listen on #{listener.join(":")}: #{e.message}\n")
          return 1
        end
        redirect = start_http_redirect(options, tls_port)
        pidfile = options["--pidfile"]
        Server::Deploy.write_pidfile(pidfile) if pidfile
        unless reactor
          if options.key?(HTTP1) || config.http1
            require "tana/server/http1"
            Server::HTTP1.enable(server)
          elsif options.key?(HTTP1_WEBSOCKET) || config.http1_websocket
            require "tana/server/upgrade"
            Server::Upgrade.enable(server)
          end
        end
        $stderr.write(boot_summary(reactor, 1, config.max_threads))
        on_reload =
          if context
            lambda do
              fresh = tls_context(options)
              server.reload_tls(fresh) unless fresh == :invalid || fresh.nil?
            end
          end
        lifecycle = Server::Lifecycle.new(
          server,
          notify_socket: ENV["NOTIFY_SOCKET"],
          watchdog_usec: ENV["WATCHDOG_USEC"].to_i,
          notify_file: options["--notify-file"],
          on_reload: on_reload,
        )
        control =
          if options["--control-unix"]
            ctl_srv = Server::Control.new(options["--control-unix"], server: server, lifecycle: lifecycle)
            ctl_srv.start
            ctl_srv
          end
        begin
          lifecycle.run
        ensure
          control&.stop
          redirect&.stop
          Server::Deploy.remove_pidfile(pidfile) if pidfile
          log.close if owned_log
        end
        0
      end

      def self.tls_context(options)
        return nil unless options["--tls-cert"]

        require "tana/server/tls"
        client_ca = options["--tls-client-ca"] ? File.read(options["--tls-client-ca"]) : nil
        client_cert = options["--tls-client-cert"] ? File.read(options["--tls-client-cert"]) : nil
        Server::TLS.context(
          File.read(options["--tls-cert"]),
          File.read(options["--tls-key"]),
          client_ca: client_ca,
          client_cert: client_cert,
        )
      rescue Error, SystemCallError => e
        $stderr.write("tana: tls: #{e.message}\n")
        :invalid
      end

      def self.load_app(file, options)
        if file.end_with?(".ru")
          require "tana/cli/rackup"
          Rackup.app(file, options.key?("--lint"))
        else
          load(File.expand_path(file))
          app = Tana.app
          if app.nil?
            $stderr.write("tana: #{file} did not set Tana.app\n")
            return nil
          end
          app
        end
      end

      def self.resolve_workers(config, options, env = ENV)
        return options["--workers"].to_i if options.key?("--workers")
        return config.workers if config.workers > 1

        env_workers = env["WEB_CONCURRENCY"].to_i
        env_workers > 1 ? env_workers : config.workers
      end

      def self.start_http_redirect(options, tls_port)
        redirect_fd = ENV.delete("TANA_REDIRECT_FD")
        if redirect_fd && !redirect_fd.empty?
          redirect = Server::Deploy::HTTPRedirect.from_fd(redirect_fd.to_i, https_port: tls_port || 443)
          port = redirect.start
          $stderr.write("tana: redirecting HTTP on fd://#{redirect_fd} (port #{port}) -> https (port #{tls_port || 443})\n")
          return redirect
        end
        return nil unless options["--redirect-http"]

        redirect = Server::Deploy::HTTPRedirect.new(host(options), options["--redirect-http"].to_i, https_port: tls_port || 443)
        port = redirect.start
        $stderr.write("tana: redirecting HTTP on #{host(options)}:#{port} -> https (port #{tls_port || 443})\n")
        redirect
      end

      def self.wrap_app(app, config)
        Server::AppStack.wrap(app, config)
      end

      def self.configure_app(config, options, trusted_proxy, env = ENV)
        if options["--threads"]
          config.max_threads = options["--threads"].to_i
        elsif config.max_threads == 16 && env["RAILS_MAX_THREADS"].to_i > 0
          config.max_threads = env["RAILS_MAX_THREADS"].to_i
        end
        if options.key?("--workers")
          config.workers = options["--workers"].to_i
        elsif config.workers == 1 && env["WEB_CONCURRENCY"].to_i > 0
          config.workers = env["WEB_CONCURRENCY"].to_i
        end
        config.health_path = options["--health-path"] if options["--health-path"]
        config.metrics_path = options["--metrics-path"] if options["--metrics-path"]
        config.worker_max_requests = options["--worker-max-requests"].to_i if options["--worker-max-requests"]
        config.worker_max_rss_mb = options["--worker-max-rss-mb"].to_i if options["--worker-max-rss-mb"]
        config.compress = true if options.key?(COMPRESS)
        config.public_dir = options["--public"] if options["--public"]
        config.x_sendfile = true if options.key?(X_SENDFILE)
        if options["--x-sendfile-root"]
          config.x_sendfile = true
          config.x_sendfile_root = options["--x-sendfile-root"]
        end
        config.asset_cache_bytes = options["--asset-cache-mb"].to_i * 1_048_576 if options["--asset-cache-mb"]
        config.access_log_query = false if options.key?(ACCESS_LOG_NO_QUERY)
        if options["--access-log-format"]
          fmt = options["--access-log-format"].downcase
          raise ArgumentError, "invalid --access-log-format #{fmt.inspect}" unless fmt == "logfmt" || fmt == "json"

          config.access_log_format = fmt == "json" ? :json : :logfmt
          config.access_log = true if config.access_log.nil? || config.access_log == false
        end
        config.access_log_format = :json if config.access_log == :json
        config.proxy = trusted_proxy if trusted_proxy
        config
      end

      def self.serve_cluster(file, options, listeners, trusted_proxy, workers, preloaded_app: nil, script: nil)
        require "tana/server/cluster"
        loader =
          if preloaded_app.nil?
            lambda do
              app = load_app(file, options)
              raise "failed to load #{file}" if app.nil?

              [app, configure_app(Tana.config, options, trusted_proxy)]
            end
          end
        after_fork = lambda do |slot|
          config = Tana.config
          config.access_log = true if options["--access-log"]
          config.after_fork&.call(slot)
        end
        base_config = configure_app(Tana.config, options, trusted_proxy)
        context = tls_context(options)
        return 1 if context == :invalid

        on_reload_tls =
          if context
            lambda do
              fresh = tls_context(options)
              fresh == :invalid ? nil : fresh
            end
          end
        reexec_argv =
          if script
            reexec_args = options.flat_map do |name, value|
              next [] if name == LISTEN || name == "--unix" || name == "--port" || name == "--host"
              next [name] if name == "--access-log" || name == "--lint" || name == HTTP1 || name == HTTP1_WEBSOCKET ||
                             name == REACTOR || name == PRELOAD || name == PROXY_PROTOCOL || name == REUSE_PORT ||
                             name == COMPRESS || name == X_SENDFILE || name == ACCESS_LOG_NO_QUERY ||
                             name == TLS_FLAG || name == TLS_INSECURE

              (name == TRUST_PROXY || name == PATH_OPT || name == HEADER_OPT) ? value.split("\n").flat_map { |one| [name, one] } : [name, value]
            end
            library = File.expand_path("../..", __dir__)
            [RbConfig.ruby, "-I", library, script, "serve", file, *reexec_args]
          end
        pidfile = options["--pidfile"]
        pidfile_written = false
        control = nil
        cluster = nil
        replacing = !ENV["TANA_REEXEC_READY_FD"].nil? && !ENV["TANA_REEXEC_READY_FD"].empty?
        on_ready = lambda do
          if pidfile
            Server::Deploy.write_pidfile(pidfile)
            pidfile_written = true
          end
          if options["--control-unix"]
            ctl_srv = Server::Control.new(options["--control-unix"], cluster: cluster)
            ctl_srv.start(replace: replacing)
            control = ctl_srv
          end
        end
        cluster = Server::Cluster.new(
          workers: workers,
          app: preloaded_app,
          app_loader: loader,
          config: base_config,
          reactor: options.key?(REACTOR) ? true : nil,
          http1: options.key?(HTTP1) ? true : nil,
          http1_websocket: options.key?(HTTP1_WEBSOCKET) ? true : nil,
          preload: !preloaded_app.nil? || options.key?(PRELOAD) || base_config.preload,
          after_fork: after_fork,
          notify_socket: ENV["NOTIFY_SOCKET"],
          watchdog_usec: ENV["WATCHDOG_USEC"].to_i,
          notify_file: options["--notify-file"],
          access_log_io: $stdout,
          on_reload_tls: on_reload_tls,
          reexec_argv: reexec_argv,
          on_ready: on_ready,
        )
        reuse_port = options.key?(REUSE_PORT)
        tls_port = nil
        listeners.each do |listener|
          if listener.length == 1
            cluster.listen_unix(listener[0])
            $stderr.write("tana: listening on #{listener[0]}\n")
          elsif listener.length == 3
            fd = listener[1].to_i
            port = cluster.listen_fd(fd, tls_context: context, proxy_protocol: options.key?(PROXY_PROTOCOL))
            tls_port ||= port if context && port > 0
            $stderr.write("tana: listening on fd://#{fd}#{" with TLS" if context}\n")
          else
            host = listener[0]
            port =
              if context
                cluster.listen_tls(host, listener[1].to_i, context, proxy_protocol: options.key?(PROXY_PROTOCOL), reuse_port: reuse_port)
              else
                cluster.listen_tcp(host, listener[1].to_i, reuse_port: reuse_port)
              end
            tls_port ||= port if context
            $stderr.write("tana: listening on #{host.include?(":") ? "[#{host}]" : host}:#{port}#{" with TLS" if context}\n")
          end
        rescue SystemCallError, SocketError => e
          $stderr.write("tana: cannot listen on #{listener.join(":")}: #{e.message}\n")
          return 1
        end
        redirect = start_http_redirect(options, tls_port)
        cluster.extra_fd("TANA_REDIRECT_FD", redirect.socket) if redirect
        $stderr.write(boot_summary(options.key?(REACTOR) || base_config.reactor, workers, base_config.max_threads))
        begin
          cluster.run
        ensure
          control&.stop
          redirect&.stop
          Server::Deploy.remove_pidfile(pidfile) if pidfile_written
        end
      end

      def self.boot_summary(reactor, workers, max_threads)
        if reactor
          workers > 1 ? "tana: mode=reactor workers=#{workers}\n" : "tana: mode=reactor\n"
        elsif workers > 1
          "tana: mode=threaded workers=#{workers} threads=#{max_threads}\n"
        else
          "tana: mode=threaded threads=#{max_threads}\n"
        end
      end

      #: (Hash[String, String]) -> Integer
      def self.health(options)
        unix = options["--unix"]
        port = (options["--port"] || "0").to_i
        tls = options.key?(TLS_FLAG) || options.key?("--tls-ca") || options.key?(TLS_INSECURE) || options.key?("--tls-sni")
        if (unix.nil? && port == 0) || (tls && port == 0)
          $stderr.write(USAGE)
          return 2
        end

        host = host(options)
        path = options["--path"] || "/up"
        timeout = (options["--timeout"] || "2").to_f
        ok = Health.check(
          unix,
          host,
          port,
          path,
          timeout,
          tls: tls,
          tls_ca: options["--tls-ca"],
          tls_insecure: options.key?(TLS_INSECURE),
          tls_sni: options["--tls-sni"],
        )
        ok ? 0 : 1
      end

      def self.tune(file, options)
        paths = options[PATH_OPT] ? options[PATH_OPT].split("\n") : ["/"]
        headers = Tune.parse_headers(options[HEADER_OPT])
        if headers.nil?
          $stderr.write("tana: --header takes \"Name: Value\"\n")
          return 2
        end
        concurrency = (options["--concurrency"] || "16").to_i
        duration = (options["--duration"] || "2").to_f
        if concurrency < 1 || duration <= 0.0
          $stderr.write(USAGE)
          return 2
        end
        max_workers = options["--max-workers"] ? options["--max-workers"].to_i : nil
        max_rss_mb = (options["--max-rss-mb"] || "0").to_i
        Tune.run(
          file,
          paths: paths,
          headers: headers,
          concurrency: concurrency,
          duration: duration,
          http1: options.key?(HTTP1),
          lint: options.key?("--lint"),
          max_workers: max_workers,
          max_rss_mb: max_rss_mb,
          write_path: options["--write"],
        )
      end

      def self.ctl(options, action = nil)
        unix = options["--unix"]
        if unix.nil? || action.nil? || !Server::Control::ACTIONS.include?(action.downcase)
          $stderr.write(USAGE)
          return 2
        end

        response = Server::Control.send_command(unix, action.downcase)
        $stdout.write(response)
        response.include?("\"ok\":true") ? 0 : 1
      rescue SystemCallError, IOError => e
        $stderr.write("tana: ctl: #{e.message}\n")
        1
      end
    end
  end
end
