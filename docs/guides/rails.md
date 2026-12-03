# Rack, Rails, and Action Cable

Tana wraps Rack 3 applications with `Tana::Rack::Adapter` (`lib/tana/rack.rb`) and integrates with `rackup` and `rails server` through `Rackup::Handler::Tana`. Because the Rack and Action Cable adapters depend on CRuby `Hash` environments and `Tempfile`, they run on CRuby only and are excluded from Spinel builds.

## Serving Rack apps

When `tana serve` is given a `.ru` file, it builds the application with `Tana::Rack::Builder` (`use`, `run`, `map`, `warmup`, and `freeze_app`) and wraps it in `Tana::Rack::Adapter` without requiring the `rack` gem:

```sh
tana serve config.ru --h1 --port 9292
```

Pass `--lint` during development or testing to wrap the application in `Rack::Lint` (requires the `rack` gem). You can also start the server through `rackup`:

```sh
rackup -s tana -p 9292 config.ru
```

For `rackup -s tana` and `rails server -u tana`, pass handler options with `-O`:

| Handler option | Behavior |
|---|---|
| `Host=HOST`, `Port=PORT` | TCP bind host and port (default `127.0.0.1:9292`). |
| `Unix=PATH` | Listen on a UNIX socket. |
| `Threads=COUNT` | Maximum worker threads (`max_threads`). |
| `Workers=COUNT` | Number of forked worker processes. |
| `Config=PATH` | Configuration file path (defaults to `config/tana.rb` when present). |
| `HealthPath=PATH` | Built-in health check path answered on the reader thread. |
| `Http1=BOOL` | Enable HTTP/1.1 and WebSocket upgrades (default `true`). |
| `Http1Websocket=BOOL` | Enable HTTP/1.1 for WebSocket upgrades only. |
| `Reactor=BOOL` | Run the single-threaded fiber reactor. |
| `TlsCert=PEM`, `TlsKey=PEM` | Enable TLS 1.3 on the TCP listener. Supply both options together; rejected on UNIX sockets. |
| `ProxyProtocol=BOOL` | Expect PROXY protocol v2 before TLS handshakes (requires TLS). |
| `AccessLog=BOOL` | Write one access log line per request to stderr. |

## Running Rails

Start a Rails 8 application with Tana:

```sh
rails server -u tana
```

Put shared server settings in `config/tana.rb` or a Rails initializer such as `config/initializers/tana.rb`:

```ruby
Tana.configure do |config|
  config.mode = :reactor
  config.workers = 4
end
```

In reactor mode, concurrent requests run in separate fibers on a single thread. Because Rails defaults to thread-level state isolation, overlapping fibers would otherwise share an Active Record connection and transaction state. To give each request its own lease, set fiber isolation inside the application class in `config/application.rb` before Rails boots:

```ruby
config.active_support.isolation_level = :fiber
```

Threaded mode can keep the Rails default.

When running behind a TLS-terminating proxy with Rails `force_ssl` enabled, configure the proxy to send the forwarded scheme (`Forwarded` or `X-Forwarded-Proto`) and pass `--trust-proxy`, `--proxy-header`, and `--proxy-scheme` to `tana serve`. Otherwise, Rails sees plain `http` and redirects clients in a loop. Only enable `assume_ssl` when the edge guarantees HTTPS for every request.

Finally, size the Active Record connection pool to cover all active threads or fibers per worker process, plus headroom during restarts when replacement workers overlap draining workers. See [Rack adapter policy](../policy/rack.md) for environment keys, streaming rules, and upload spooling behavior.

## Action Cable

Tana includes an Action Cable adapter (`lib/tana/action_cable.rb`) that runs Action Cable over `Tana::WebSocket::Connection` without `rack.hijack`. Enable it with a one-line initializer:

```ruby
# config/initializers/tana.rb
require "tana/action_cable"
```

Tana does not register a Railtie or auto-load this file. Requiring `tana/action_cable` prepends onto `ActionCable::Server::Socket` at load time on Rails 8.2 (or hooks `ActiveSupport.on_load(:action_cable_connection)` to prepend onto `ActionCable::Connection::Base` on Rails 7.2 through 8.1) and swaps Action Cable's internal socket wrapper whenever `env["tana.websocket"]` is present. Existing channels, subscriptions, pubsub adapters, cookies, sessions, and `Origin` checks continue to work without changes.

Keep two operational bounds in mind:

* Each Action Cable connection occupies one tunnel thread, capped by `Config#max_tunnels` (default 1,024). Connections above the limit receive `503`.
* Broadcasts use `enqueue` so a slow client cannot block Action Cable worker threads. If a client's queued outbound data exceeds `Config#tunnel_max_pending_bytes` (default 1 MiB, or `Tana::ActionCable.max_pending_bytes`), Tana closes the connection with status code 1008 (`WEBSOCKET-SLOW-CONSUMER`).

See [Action Cable adapter policy](../policy/action_cable.md) for keepalive behavior, proxy reuse settings, and per-connection memory usage.

## Rack full hijack

On cleartext HTTP/1 listeners, Rack applications can call `env["rack.hijack"]` to take over the underlying socket. Calling the proc returns a Ruby IO socket, stops Tana's HTTP parser on that connection, and causes Tana to ignore the returned Rack response tuple. The application must write the complete HTTP response and close the socket:

```ruby
run lambda { |env|
  hijack = env["rack.hijack"]
  next [200, { "content-type" => "text/plain" }, ["hello"]] unless hijack

  io = hijack.call
  begin
    io.write("HTTP/1.1 200 OK\r\nContent-Length: 5\r\nConnection: close\r\n\r\nhello")
  ensure
    io.close
  end
  [200, {}, []]
}
```

Read from the hijacked socket using Ruby IO methods such as `readpartial` or `read_nonblock` so bytes already buffered by Tana are preserved. After hijack, the application is responsible for all timeouts and socket cleanup. Tana omits `env["rack.hijack"]` on HTTP/2, direct TLS, chunked requests, and disk-spooled request bodies, and does not advertise partial hijack (`rack.hijack?`).
