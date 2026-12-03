# Tana documentation

Tana is a web application server for CRuby 4.0+ and Spinel. It serves native Ruby applications as well as Rack 3, Rails, and Action Cable applications over HTTP/2, HTTP/1.1, WebSockets, and Server-Sent Events.

## Motivation and design

The Rack and Puma stack is difficult to modernize in place because of backwards-compatibility constraints and multi-stakeholder consensus requirements. Tana bypasses that bottleneck with a clean native server architecture, while providing compatibility adapters for Rack 3 and Action Cable.

### Parsing

Protocol and header parsers are single-pass, linear-time byte scanners. They enforce explicit size bounds and use no regular expressions, which eliminates ReDoS risks and parser ambiguity.

Request data is stored as flat integer spans over packed buffers. On CRuby, this layout keeps per-request object allocations low. Under Spinel, the same code compiles to unboxed loops. Because the parsers have no I/O dependencies, other servers and tools can also use them standalone.

### Concurrency

Tana provides **thread-pool**, **fiber reactor**, and **multi-process** concurrency models to fit different workloads. The fiber reactor includes a pure-Ruby `Fiber::Scheduler` and optionally uses [io-event](https://github.com/socketry/io-event) for high-concurrency connections. Run `tana tune` against your application to benchmark candidate setups and select a configuration.

### Protocol policies

Every parser and protocol rule is documented under [policy/index.md](policy/index.md) and verified against HAProxy, nginx, Caddy, browsers, `h2spec`, Autobahn, and `rack-proof`.

## Requirements and compatibility

* **Runtime:** CRuby 4.0+ or Spinel (for native applications). Ruby 3.x is not supported.
* **Platform:** POSIX systems (Linux and macOS). Clustering relies on `fork`, control and local listeners use UNIX sockets, and Linux supports systemd readiness notifications and socket activation.
* **Dependencies:** No mandatory runtime gems. Tana includes its own `.ru` builder and Rack 3 adapter, so the `rack` gem is needed only for `--lint` or `rackup`, and `io-event` is optional for reactor I/O.
* **Frameworks:** Tested against Rack 3, Rails 8 (including Active Record and Action Cable), Sinatra 4, Grape 4, and Hanami 3. Rack 2 is not supported.

## Scope and limitations

* Direct TLS listeners accept TLS 1.3 only, and HTTP/3 (QUIC) is not implemented.
* Action Cable runs one tunnel thread per connection, capped at 1,024 per process by default. High-fanout workloads require multiple worker processes or a dedicated event-loop WebSocket server.
* Input parsing is stricter than RFC grammars where modern clients agree. For example, Tana rejects bare LF line endings in HTTP/1, duplicate `Content-Type` headers, and header names containing `_`. All narrower rules are listed in [Policy index](policy/index.md).

## Quickstart

Run the native example application over HTTP/1.1 from the repository root and open [localhost:9292](http://127.0.0.1:9292/):

```sh
tana serve examples/app.rb --h1 --port 9292
```

Serve a Rack application with four fiber-reactor workers:

```sh
tana serve config.ru --reactor --workers 4 --port 9292
```

Start a Rails application with Tana:

```sh
rails server -u tana
```

Store shared defaults in `config/tana.rb` or a Rails initializer such as `config/initializers/tana.rb`, which `tana serve` and `Rackup::Handler::Tana` load automatically when present:

```ruby
Tana.configure do |config|
  config.mode = :reactor
  config.workers = 4
end
```

## Guides

* [Protocols](guides/protocols.md): HTTP/1.1, HTTP/2, WebSockets, Server-Sent Events, protocol flags, and ALPN behavior.
* [Rack, Rails, and Action Cable](guides/rails.md): Rack 3 and Rails integration, fiber isolation, Action Cable, and full socket hijack.
* [Concurrency and tuning](guides/concurrency.md): thread pool versus fiber reactor, multi-process clusters, worker recycling, and `tana tune`.
* [Deployment](guides/deployment.md): reverse proxies, direct TLS 1.3, mTLS, SNI, PROXY protocol v2, static files, caching, and compression.
* [Operations](guides/operations.md): zero-downtime restarts, live TLS reloads, `tana ctl`, health checks, metrics, access logs, and systemd.

## Reference

* [CLI reference](reference/cli.md): `tana serve`, `tana health`, `tana tune`, `tana ctl`, environment variables, and exit codes.
* [Configuration reference](reference/configuration.md): `Tana::Server::Config` attributes, defaults, and resource budgets.
* [Native API and Spinel](reference/native_api.md): `Tana.app`, `Tana::Request`, `Tana::Response`, uploads, `send_file`, SSE, WebSockets, and Spinel builds.

## Protocol policies

* [Policy index](policy/index.md): parser, protocol, adapter, and deployment policies, plus the complete index of Tana rule ids.

## Development

* [Testing](development/testing.md): unit, integration, framework, browser, and conformance suites (`h2spec`, Autobahn, and `rack-proof`).
* [Benchmarks and profiling](development/benchmarks.md): allocation profiling, throughput and latency benchmarks, and cluster soak tests.
