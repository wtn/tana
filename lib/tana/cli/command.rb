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
        usage: tana serve FILE [--listen ADDRESS]... [--unix PATH] [--unix-mode MODE] [--port PORT [--host HOST]]
                               [--reuse-port] [--h2 | --h2c] [--h1 | --h1-websocket] [--reactor]
                               [--workers COUNT] [--preload] [--config PATH]
                               [--worker-max-requests COUNT] [--worker-max-rss-mb MB]
                               [[--trust-proxy ADDRESS]... --proxy-header NAME [--proxy-scheme] [--proxy-host]]
                               [--threads COUNT] [--tls-cert PEM --tls-key PEM
                                 [--tls-client-ca PEM] [--tls-client-cert PEM] [--proxy-protocol]
                               [--redirect-http PORT]] [--pidfile PATH] [--control-unix PATH]
                               [--health-path PATH] [--metrics-path PATH] [--compress]
                               [--public DIR [--public-prefix PATH]] [--x-sendfile]
                               [--x-sendfile-root DIR] [--asset-cache-mb MB]
                               [--timeslice MS] [--no-yjit] [--access-log] [--access-log-format logfmt|json]
                               [--access-log-query] [--notify-file PATH] [--lint]
               tana health (--unix PATH | --port PORT [--host HOST] [--h1 | --h2 | --h2c] [--tls] [--tls-ca PEM] [--tls-sni HOST] [--tls-insecure]) [--path PATH] [--timeout SECONDS]
               tana tune FILE [--path PATH]... [--header "NAME: VALUE"]...
                              [--concurrency COUNT] [--duration SECONDS] [--runs COUNT] [--h1 | --h2c]
                              [--max-workers COUNT] [--max-rss-mb MB] [--max-p99-ms MS] [--min-samples COUNT]
                              [--write PATH] [--lint] [--no-yjit]
               tana ctl --unix PATH (status | stats | restart | reload | threads | stop)

        serve   loads FILE, which sets Tana.app to an object with
                call(request, response), and serves the app until SIGTERM
                or SIGINT. --listen adds a listener and
                may be repeated: unix:PATH for a UNIX socket, HOST:PORT for
                TCP, [ADDRESS]:PORT for an IPv6 address. --unix PATH is
                --listen unix:PATH, and --port with --host is one more TCP
                listener. With none of them the listener is 127.0.0.1:9292. FILE may change Tana.config. Ruby is started
                with RUBY_THREAD_TIMESLICE=10 when the variable is unset;
                --timeslice sets another value, and --timeslice 0 leaves the
                variable alone. Serve and tune enable YJIT when available.
                Use --no-yjit to keep Ruby's initial setting. Both commands
                respect RUBY_YJIT_ENABLE and JIT opt-outs in RUBYOPT.
                A FILE that ends in .ru is a Rack config file
                (config.ru): Tana builds the app with Tana::Rack::Builder and
                runs it through Tana::Rack::Adapter (--lint wraps the app in
                Rack::Lint and requires the rack gem).
                --h1 serves HTTP/1.1 only. --h2c serves cleartext HTTP/2
                only. --h2 serves HTTP/2 over TLS and requires --tls-cert
                and --tls-key on TCP listeners. Combine --h1 with --h2c or --h2 to serve
                both protocols on the same socket.
                --reactor runs the single-threaded CRuby Fiber reactor
                with one fiber per connection/stream. Without protocol
                flags the reactor serves both protocols and the threaded
                server defaults to HTTP/2.
                --workers COUNT forks COUNT worker processes sharing the
                listening sockets, with crash supervision and SIGUSR1 rolling
                restarts. --preload loads FILE in the supervisor before forking.
                --config PATH loads a Ruby configuration file (otherwise
                config/tana.rb is loaded automatically if present).
                --h1-websocket serves HTTP/2 and accepts HTTP/1.1 only
                for WebSocket upgrades. Other HTTP/1.x requests get 426.
                --tls-cert and --tls-key enable TLS 1.3 on TCP listeners.
                UNIX sockets stay cleartext. The first file holds the
                certificate of the server and then its chain, and the second
                the private key. --tls-client-ca requires a client certificate
                signed by a CA in PEM; --tls-client-cert pins one or more
                client public certificates in PEM (alone or with
                --tls-client-ca). --proxy-protocol reads a PROXY protocol v2
                header before the TLS handshake on each TLS listener.
                --trust-proxy accepts a trusted proxy address or prefix.
                Repeat the option to trust several proxies. Use an
                IP address or CIDR prefix (127.0.0.1, 10.0.0.0/8, ::1), unix
                to trust peers on UNIX socket listeners, or tls to trust peers
                authenticated by --tls-client-ca or --tls-client-cert.
                --proxy-header is required with --trust-proxy and takes
                forwarded or x-forwarded-for for the client address.
                --proxy-scheme and --proxy-host enable scheme and host
                from the selected header family. Enable each option only
                when the proxy sets the corresponding value.
        health  makes one request to the health path of a running server
                and exits 0 for status 200, else 1. The request is HTTP/2,
                or HTTP/1.1 with --h1. --h2 and the --tls options connect
                over TLS (ALPN h2, or http/1.1 with --h1).
        tune    benchmarks FILE across thread-pool, fiber reactor, and
                cluster configs on a local UNIX socket and prints a
                recommended config/tana.rb snippet.
        ctl     sends a control command over --control-unix PATH.
      TEXT

      TIMESLICE = "RUBY_THREAD_TIMESLICE".freeze
      YJIT = "RUBY_YJIT_ENABLE".freeze
      NO_YJIT = "--no-yjit".freeze
      # A program compiled by Spinel has its app linked in: it sets
      # Tana.app before run, and script is the path of the program.
      COMPILED = RUBY_ENGINE == "spinel"
      LISTEN = "--listen".freeze
      H1 = "--h1".freeze
      H2 = "--h2".freeze
      H2C = "--h2c".freeze
      H1_WEBSOCKET = "--h1-websocket".freeze
      REACTOR = "--reactor".freeze
      PRELOAD = "--preload".freeze
      TRUST_PROXY = "--trust-proxy".freeze
      PROXY_SCHEME = "--proxy-scheme".freeze
      PROXY_HOST = "--proxy-host".freeze
      ACCESS_LOG_QUERY = "--access-log-query".freeze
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
      FLAGS = [
        "--access-log", "--lint", H1, H1_WEBSOCKET, H2, H2C, REACTOR, PRELOAD,
        PROXY_PROTOCOL, REUSE_PORT, COMPRESS, X_SENDFILE, ACCESS_LOG_NO_QUERY,
        PROXY_SCHEME, PROXY_HOST, ACCESS_LOG_QUERY, TLS_FLAG, TLS_INSECURE, NO_YJIT,
      ].freeze
      HEALTH_AND_TUNE_OPTIONS = %w[
        --tls --tls-ca --tls-sni --tls-insecure --path --timeout --header
        --concurrency --duration --runs --max-workers --max-rss-mb
        --max-p99-ms --min-samples --write
      ].freeze

      VALUE_OPTIONS = %w[
        --listen --unix --unix-mode --port --host --workers --config --worker-max-requests
        --worker-max-rss-mb --trust-proxy --proxy-header --threads --tls-cert
        --tls-key --tls-client-ca --tls-client-cert --redirect-http --pidfile
        --control-unix --health-path --metrics-path --public --public-prefix --x-sendfile-root
        --asset-cache-mb --timeslice --access-log-format --notify-file --tls-ca
        --tls-sni --path --timeout --header --concurrency --duration --runs --max-workers
        --max-rss-mb --max-p99-ms --min-samples --write
      ].freeze

      # Runs the command and returns the exit status. script is the
      # path of the tana executable, for the start with the timeslice.
      #: (Array[String], String) -> Integer
      def self.run(arguments, script)
        arguments = arguments.dup
        command = arguments.shift
        file = (command == "serve" || command == "tune") ? arguments.shift : nil
        if command == "tune" && file && !file.start_with?("--") && !File.file?(file)
          $stderr.write("tana tune: file not found: #{file}\n")
          return 2
        end
        ctl_action = nil
        if command == "ctl" && !arguments.empty? && !arguments.last.start_with?("--")
          ctl_action = arguments.first.start_with?("--") ? arguments.pop : arguments.shift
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
          if FLAGS.include?(name)
            options[name] = "true"
          elsif VALUE_OPTIONS.include?(name)
            value = arguments.shift
            return nil if value.nil?

            # --listen, --trust-proxy, --path and --header may be repeated:
            # their values are joined by newlines.
            previous = (name == LISTEN || name == TRUST_PROXY || name == PATH_OPT || name == HEADER_OPT) ? options[name] : nil
            options[name] = previous ? "#{previous}\n#{value}" : value
          else
            return nil
          end
        end
        options
      end

      # The listeners of `tana serve` as [path] for a UNIX socket,
      # [host, port] for TCP, or ["fd", fd, ""] for an inherited file
      # descriptor, or nil with a message on standard error for a
      # --listen value that is none of them.
      #: (Hash[String, String], ?Hash[String, String]) -> Array[Array[String]]?
      def self.listeners(options, env = ENV.to_h)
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
      def self.default_port(env = ENV.to_h)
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

      # The Server::Proxy from --trust-proxy and --proxy-header, which
      # go together, or nil when neither is set. Returns :invalid
      # (writing to standard error) when an option is invalid.
      def self.proxy(options)
        raw = options[TRUST_PROXY]
        header = options[PROXY_HEADER]
        if raw.nil?
          if header.nil? && (options.key?(PROXY_SCHEME) || options.key?(PROXY_HOST))
            $stderr.write("tana: --proxy-scheme and --proxy-host require --trust-proxy and --proxy-header\n")
            return :invalid
          end
          return nil if header.nil?

          $stderr.write("tana: #{PROXY_HEADER} requires #{TRUST_PROXY}\n")
          return :invalid
        end
        if header.nil?
          $stderr.write("tana: #{TRUST_PROXY} requires #{PROXY_HEADER} forwarded or #{PROXY_HEADER} x-forwarded-for\n")
          return :invalid
        end
        field =
          case header.downcase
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
        Server::Proxy.new(field, addresses, unix: unix, tls: tls, scheme: options.key?(PROXY_SCHEME), host: options.key?(PROXY_HOST))
      rescue Error => e
        $stderr.write("tana: #{TRUST_PROXY}: #{e.message}\n")
        :invalid
      end

      #: (String, Hash[String, String], String) -> Integer
      def self.serve(file, options, script)
        invalid = HEALTH_AND_TUNE_OPTIONS.find { |name| options.key?(name) }
        if invalid
          $stderr.write("tana serve: unsupported option #{invalid}\n")
          return 2
        end

        mode = options["--unix-mode"]
        threads = options["--threads"]
        if (mode && (mode.empty? || mode.length > 4 || !mode.delete("0-7").empty? || mode.to_i(8) > 0o777)) ||
           (options["--port"] && !valid_port?(options["--port"])) ||
           (options["--redirect-http"] && !valid_port?(options["--redirect-http"])) ||
           (threads && (!threads.delete("0-9").empty? || threads.to_i < 1))
          $stderr.write(USAGE)
          return 2
        end

        listeners = listeners(options)
        return 2 if listeners.nil?

        trusted_proxy = proxy(options)
        return 2 if trusted_proxy == :invalid

        if options.key?(H2) && listeners.any? { |listener| unix_listener?(listener) }
          $stderr.write("tana: --h2 requires TLS on TCP listeners. Use --h2c for UNIX sockets.\n")
          return 2
        end

        # The TLS options need both files and a TCP listener.
        has_client_auth = options.key?("--tls-client-ca") || options.key?("--tls-client-cert")
        if (options.key?(H1) && options.key?(H1_WEBSOCKET)) ||
           (options.key?(H2) && !options.key?("--tls-cert")) ||
           (options.key?(H2C) && options.key?("--tls-cert")) ||
           options.key?("--tls-cert") != options.key?("--tls-key") ||
           (options.key?("--tls-cert") && listeners.all? { |listener| unix_listener?(listener) }) ||
           (options.key?(PROXY_PROTOCOL) && (!options.key?("--tls-cert") || !trusted_proxy)) ||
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
        if !COMPILED && !reactor && timeslice > 0 && ENV[TIMESLICE].nil?
          # Ruby reads the variable once, when it starts. RUBYLIB keeps
          # this copy of the library on the load path.
          library = File.expand_path("../..", __dir__)
          paths = [library, ENV["RUBYLIB"]].compact.join(File::PATH_SEPARATOR)
          arguments = options.flat_map do |name, value|
            next [name] if FLAGS.include?(name)

            (name == LISTEN || name == TRUST_PROXY) ? value.split("\n").flat_map { |one| [name, one] } : [name, value]
          end
          exec({ TIMESLICE => timeslice.to_s, "RUBYLIB" => paths }, RbConfig.ruby, script, "serve", file, *arguments)
        end

        # Before the fork, so that the workers of a cluster inherit it.
        enable_yjit unless options.key?(NO_YJIT)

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
        raw_app.on_event = ->(name) { server.counters.count(name) } if raw_app.respond_to?(:on_event=)
        context = tls_context(options, config.protocol)
        return 1 if context == :invalid
        reuse_port = options.key?(REUSE_PORT)
        tls_port = nil
        listeners.each do |listener|
          if listener.length == 1
            server.listen_unix(listener[0], mode: options.fetch("--unix-mode", "0600").to_i(8))
            $stderr.write("tana: listening on #{listener[0]}\n")
          elsif listener.length == 3
            fd = listener[1].to_i
            tls = context && !unix_listener?(listener)
            if tls
              if reactor
                port = server.listen_fd(fd, tls_context: context, proxy_protocol: options.key?(PROXY_PROTOCOL))
              else
                port = Server::SocketActivation.listen_tls_fd(server, fd, context, proxy_protocol: options.key?(PROXY_PROTOCOL))
              end
              tls_port ||= port if port > 0
            else
              server.listen_fd(fd)
            end
            $stderr.write("tana: listening on fd://#{fd}#{" with TLS" if tls}\n")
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
          if config.http1
            require "tana/server/http1"
            Server::HTTP1.enable(server)
          elsif config.http1_websocket
            require "tana/server/upgrade"
            Server::Upgrade.enable(server)
          end
        end
        $stderr.write(boot_summary(reactor, 1, config.max_threads))
        Server::Metrics.warn_proxy(config)
        on_reload =
          if context
            lambda do
              fresh = tls_context(options, config.protocol)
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

      # Turns YJIT on unless the environment decides, Ruby was built
      # without it, or ZJIT runs.
      # @rbs return: void
      def self.enable_yjit(env = ENV)
        return if COMPILED || env[YJIT]
        return if !defined?(RubyVM::YJIT) || RubyVM::YJIT.enabled?
        return if defined?(RubyVM::ZJIT) && RubyVM::ZJIT.enabled?

        env["RUBYOPT"].to_s.split.each do |option|
          return if option == "--yjit-disable"
          next unless option.start_with?("--disable-", "--disable=")

          option.byteslice("--disable-".bytesize..).split(",").each do |feature|
            return if feature == "yjit" || feature == "jit" || feature == "all"
          end
        end
        RubyVM::YJIT.enable
        nil
      end

      def self.unix_listener?(listener)
        listener.length == 1 || (listener.length == 3 && Server::SocketActivation.unix_fd?(listener[1].to_i))
      rescue SystemCallError, IOError, SocketError, ArgumentError
        false
      end

      def self.protocol(options)
        http2 = options.key?(H2) || options.key?(H2C)
        return http2 ? :both : :h1 if options.key?(H1)
        return :h1_websocket if options.key?(H1_WEBSOCKET)
        return :h2 if http2

        nil
      end

      # The TLS context of the --tls-cert and --tls-key options, with
      # ALPN for selected, the protocol of the server.
      def self.tls_context(options, selected = protocol(options))
        return nil unless options["--tls-cert"]

        require "tana/server/tls"
        client_ca = options["--tls-client-ca"] ? File.read(options["--tls-client-ca"]) : nil
        client_cert = options["--tls-client-cert"] ? File.read(options["--tls-client-cert"]) : nil
        Server::TLS.context(
          File.read(options["--tls-cert"]),
          File.read(options["--tls-key"]),
          client_ca: client_ca,
          client_cert: client_cert,
          protocol: selected,
        )
      rescue Error, SystemCallError => e
        $stderr.write("tana: tls: #{e.message}\n")
        :invalid
      end

      def self.load_app(file, options, compiled = COMPILED)
        if file.end_with?(".ru")
          require "tana/cli/rackup"
          Rackup.app(file, options.key?("--lint"))
        else
          load(File.expand_path(file)) unless compiled && Tana.app
          app = Tana.app
          if app.nil?
            $stderr.write("tana: #{file} did not set Tana.app\n")
            return nil
          end
          app
        end
      end

      # The command that starts script again: the program itself when
      # compiled, and Ruby with this copy of the library otherwise.
      #: (String, ?bool) -> Array[String]
      def self.program(script, compiled = COMPILED)
        return [script] if compiled

        [RbConfig.ruby, "-I", File.expand_path("../..", __dir__), script]
      end

      def self.resolve_workers(config, options, env = ENV.to_h)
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

      def self.configure_app(config, options, trusted_proxy, env = ENV.to_h)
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
        config.public_prefix = options["--public-prefix"] if options["--public-prefix"]
        config.x_sendfile = true if options.key?(X_SENDFILE)
        if options["--x-sendfile-root"]
          config.x_sendfile = true
          config.x_sendfile_root = options["--x-sendfile-root"]
        end
        config.asset_cache_bytes = options["--asset-cache-mb"].to_i * 1_048_576 if options["--asset-cache-mb"]
        config.access_log_query = true if options.key?(ACCESS_LOG_QUERY)
        config.access_log_query = false if options.key?(ACCESS_LOG_NO_QUERY)
        if options["--access-log-format"]
          fmt = options["--access-log-format"].downcase
          raise ArgumentError, "invalid --access-log-format #{fmt.inspect}" unless fmt == "logfmt" || fmt == "json"

          config.access_log_format = fmt == "json" ? :json : :logfmt
          config.access_log = true if config.access_log.nil? || config.access_log == false
        end
        config.access_log_format = :json if config.access_log == :json
        config.proxy = trusted_proxy if trusted_proxy
        selected = protocol(options)
        config.protocol = selected if selected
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
        context = tls_context(options, base_config.protocol)
        return 1 if context == :invalid

        on_reload_tls =
          if context
            lambda do
              fresh = tls_context(options, base_config.protocol)
              fresh == :invalid ? nil : fresh
            end
          end
        reexec_argv =
          if script
            reexec_args = options.flat_map do |name, value|
              next [] if name == LISTEN || name == "--unix" || name == "--port" || name == "--host"
              next [name] if FLAGS.include?(name)

              (name == TRUST_PROXY || name == PATH_OPT || name == HEADER_OPT) ? value.split("\n").flat_map { |one| [name, one] } : [name, value]
            end
            [*program(script), "serve", file, *reexec_args]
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
            cluster.control = ctl_srv
            control = ctl_srv
          end
        end
        cluster = Server::Cluster.new(
          workers: workers,
          app: preloaded_app,
          app_loader: loader,
          config: base_config,
          reactor: options.key?(REACTOR) ? true : nil,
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
            cluster.listen_unix(listener[0], mode: options.fetch("--unix-mode", "0600").to_i(8))
            $stderr.write("tana: listening on #{listener[0]}\n")
          elsif listener.length == 3
            fd = listener[1].to_i
            port = cluster.listen_fd(fd, tls_context: context, proxy_protocol: options.key?(PROXY_PROTOCOL))
            tls = context && !unix_listener?(listener)
            tls_port ||= port if tls
            $stderr.write("tana: listening on fd://#{fd}#{" with TLS" if tls}\n")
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
        Server::Metrics.warn_proxy(base_config)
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
        tls = options.key?(H2) || options.key?(TLS_FLAG) || options.key?("--tls-ca") || options.key?(TLS_INSECURE) || options.key?("--tls-sni")
        if options.key?(H1_WEBSOCKET) || (tls && options.key?(H2C)) ||
           (options.key?(H1) && (options.key?(H2) || options.key?(H2C))) ||
           (unix.nil? && port == 0) || (tls && (port == 0 || unix))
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
          http1: options.key?(H1),
        )
        ok ? 0 : 1
      end

      def self.tune(file, options)
        if options.key?(H2) || options.key?(H1_WEBSOCKET) || (options.key?(H1) && options.key?(H2C))
          $stderr.write(USAGE)
          return 2
        end

        paths = options[PATH_OPT] ? options[PATH_OPT].split("\n") : ["/"]
        headers = Tune.parse_headers(options[HEADER_OPT])
        if headers.nil?
          $stderr.write("tana: --header takes \"Name: Value\"\n")
          return 2
        end
        concurrency = (options["--concurrency"] || "16").to_i
        duration = (options["--duration"] || "2").to_f
        runs = (options["--runs"] || "1").to_i
        max_rss_mb = (options["--max-rss-mb"] || "0").to_i
        max_p99_ms = (options["--max-p99-ms"] || "0").to_f
        min_samples = (options["--min-samples"] || "0").to_i
        if concurrency < 1 || duration <= 0.0 || runs < 1 || max_rss_mb < 0 || max_p99_ms < 0.0 || min_samples < 0
          $stderr.write(USAGE)
          return 2
        end
        max_workers = options["--max-workers"] ? options["--max-workers"].to_i : nil
        Tune.run(
          file,
          paths: paths,
          headers: headers,
          concurrency: concurrency,
          duration: duration,
          http1: options.key?(H1),
          lint: options.key?("--lint"),
          yjit: !options.key?(NO_YJIT),
          max_workers: max_workers,
          max_rss_mb: max_rss_mb,
          max_p99_ms: max_p99_ms,
          runs: runs,
          min_samples: min_samples,
          write_path: options["--write"],
        )
      end

      def self.ctl(options, action = nil)
        unix = options["--unix"]
        if options.key?(H1) || options.key?(H1_WEBSOCKET) || options.key?(H2) || options.key?(H2C) ||
           unix.nil? || action.nil? || !Server::Control::ACTIONS.include?(action.downcase)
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
