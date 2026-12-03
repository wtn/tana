# Rack, Rails, and Action Cable

Tana wraps Rack 3 applications through `Tana::Rack::Adapter` (`lib/tana/rack.rb`) and integrates with `rackup` and `rails server` through `Rackup::Handler::Tana`. Because the Rack and Action Cable adapters rely on CRuby features such as `Hash`-based Rack environments and `Tempfile`, they run on CRuby only and are outside the Spinel build.

## Serving Rack apps

When `tana serve` receives a file ending in `.ru`, it loads the application with `Rack::Builder` and wraps it in `Tana::Rack::Adapter`:

```sh
tana serve config.ru --h1 --port 9292
```

Pass `--lint` during development or testing to wrap the app in `Rack::Lint`. You can also start a Rack app through `rackup`:

```sh
rackup -s tana -p 9292 config.ru
```

For `rackup -s tana` and `rails server -u tana`, handler options can be passed with `-O`:

| Handler option | Behavior |
|---|---|
| `Host=HOST`, `Port=PORT` | TCP listen host and port (defaults to `127.0.0.1:9292`) |
| `Unix=PATH` | Listen on a UNIX socket |
| `Threads=COUNT` | Maximum worker threads (`max_threads`) |
| `Workers=COUNT` | Number of worker processes to fork |
| `Config=PATH` | Config file path (defaults to `config/tana.rb` when present) |
| `HealthPath=PATH` | Built-in health check path answered on the reader thread |
| `Http1=BOOL` | Enable HTTP/1.1 and WebSocket upgrades (defaults to `true`) |
| `Http1Websocket=BOOL` | Enable HTTP/1.1 WebSocket upgrades only |
| `Reactor=BOOL` | Use the single-threaded fiber reactor |
| `TlsCert=PEM`, `TlsKey=PEM` | Enable TLS 1.3 on the TCP listener. Supply both options together. UNIX sockets reject TLS options. |
| `ProxyProtocol=BOOL` | Expect PROXY protocol v2 before TLS handshakes. Requires TLS. |
| `AccessLog=BOOL` | Write one access log line per request to stderr |

## Running Rails

Start a Rails 8 application with Tana as the server:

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

When running Rails with `--reactor`, set the isolation level inside the application class in `config/application.rb` before Rails boots.

```ruby
config.active_support.isolation_level = :fiber
```

The reactor runs concurrent requests in separate fibers on one thread. With Rails' default thread isolation, overlapping requests can share an Active Record connection and transaction state. Fiber isolation gives each request its own lease. Threaded mode can keep the Rails default.

In production behind a TLS-terminating proxy with Rails `force_ssl` enabled, configure the proxy to send the forwarded scheme (`Forwarded` or `X-Forwarded-Proto`) and pass `--trust-proxy`, `--proxy-header`, and `--proxy-scheme` to `tana serve`. Otherwise, Rails sees plain `http` and redirects clients back to the same URL. Only enable Rails `assume_ssl` when the deployment guarantees HTTPS at the edge.

Size your Active Record database connection pool to cover all active worker threads or fibers in each worker process, plus extra connections during worker restarts when replacement workers overlap draining workers.

See [Rack adapter policy](../policy/rack.md) for the exact Rack environment keys, streaming body rules, and `Tempfile` spooling behavior for unknown-length uploads.

## Action Cable

Tana includes an Action Cable adapter (`lib/tana/action_cable.rb`) that runs Action Cable over `Tana::WebSocket::Connection` without requiring `rack.hijack`. To enable it, add a one-line initializer:

```ruby
# config/initializers/tana.rb
require "tana/action_cable"
```

There is no Railtie and no automatic loading. Requiring `tana/action_cable` hooks into `ActiveSupport.on_load(:action_cable_connection)` and swaps Action Cable's internal socket wrapper whenever a request includes `env["tana.websocket"]`. Channels, subscriptions, pubsub adapters, cookies, sessions, and `Origin` checks continue working unchanged.

Keep two operational limits in mind for Action Cable:

* Each Action Cable connection runs on its own tunnel thread, bounded by `Config#max_tunnels` (default 1024). Connections above that limit receive `503`.
* Broadcasts call `enqueue` so a slow client cannot block Action Cable's worker threads. Clients whose queued outbound bytes exceed `Config#tunnel_max_pending_bytes` (default 1 MiB, or `Tana::ActionCable.max_pending_bytes`) are closed with code 1008 (`WEBSOCKET-SLOW-CONSUMER`).

See [Action Cable adapter policy](../policy/action_cable.md) for full details on keepalives, proxy reuse settings, and memory per connection.

## Rack full hijack

On cleartext HTTP/1 listeners, Rack apps can check `env["rack.hijack"]` to take over the underlying socket. Calling it once returns a Ruby socket; Tana stops parsing requests on that connection and ignores the Rack response tuple returned afterward. The app writes the full HTTP response and closes the socket.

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

Use Ruby IO reads such as `readpartial` or `read_nonblock` so any bytes Tana already buffered are included. After handoff, the application owns all timeouts and socket cleanup, including sockets kept open after the Rack call returns. Tana omits `env["rack.hijack"]` on HTTP/2, direct TLS, and chunked requests, and does not advertise partial hijack through `rack.hijack?`.
