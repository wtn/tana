# Tana documentation

Tana is a web application server for CRuby 4.0+ and Spinel. It runs native Ruby apps as well as Rack 3, Rails, and Action Cable apps over HTTP/2, HTTP/1.1, WebSockets, and Server-Sent Events.

## Motivation and design

The Rack + Puma architecture is outmoded, but cannot be overhauled due to backwards compatibility and stakeholder consensus requirements. So Tana breaks the logjam by removing them from the stack, while providing a compatibility layer for the Rack 3 protocol (and Action Cable).

### Parsing

Protocol and header parsers are single-pass, linear-time byte scanners. They enforce explicit size bounds and use no regular expressions, eliminating ReDoS and parser ambiguity.

Request data is stored as flat integer spans over packed buffers. On CRuby, this keeps per-request allocations low. Under Spinel, the same code compiles to unboxed loops. The parsers have no I/O dependencies and remain usable standalone from other servers.

### Concurrency

Thread-pool, fiber reactor, and multi-process concurrency are provided to accommodate different use-case scenarios. The fiber reactor uses a built-in pure-Ruby `Fiber::Scheduler` and optionally supports [io-event](https://github.com/socketry/io-event) for long-lived or high-concurrency connections.

Run `tana tune` against your app to benchmark options and find a recommended configuration.

### Protocol policies

Every protocol and parser rule is written down under [policy/index.md](policy/index.md) and verified against real proxies (HAProxy, nginx, Caddy), browsers, `h2spec`, Autobahn, and `rack-proof`.

## Requirements and compatibility

* Runtime: CRuby 4.0+ (required by `tana.gemspec`) or Spinel (for native apps).
* Platform: POSIX (Linux and macOS; clustering uses `fork`, control and local listeners use UNIX sockets, and Linux supports systemd notify and socket activation).
* Dependencies: zero mandatory runtime gems (`rack` is loaded only for `.ru` apps, and `io-event` is optional for reactor I/O).
* Frameworks: tested live against Rack 3, Rails 8 (including Active Record and Action Cable), Sinatra 4, Grape 4, and Hanami 3.

## Scope and limitations

* Tana targets Ruby 4.0+ and Rack 3 only; Rack 2 and Ruby 3.x are unsupported.
* Direct TLS listeners accept TLS 1.3 only, and HTTP/3 (QUIC) is not implemented.
* Action Cable runs one tunnel thread per connection (default cap 1,024 per process), which fits moderate per-process WebSocket counts; high-fanout workloads need multiple workers or a dedicated event-loop WebSocket server.
* Input parsing is deliberately strict where contemporary clients agree (for example, rejecting bare LF in HTTP/1, duplicate `Content-Type` headers, and header names containing `_`). Every deviation from RFC grammars is documented in [Policy index](policy/index.md).

## Quickstart

Start the native example app over HTTP/1.1 from the repository root and open [localhost:9292](http://127.0.0.1:9292/):

```sh
tana serve examples/app.rb --h1 --port 9292
```

To serve a Rack app with four fiber-reactor workers, run `tana serve` in the directory containing `config.ru`:

```sh
tana serve config.ru --reactor --workers 4 --port 9292
```

To start a Rails app with Tana, pass `-u tana` to `rails server`:

```sh
rails server -u tana
```

You can also store defaults in `config/tana.rb` (or a Rails initializer such as `config/initializers/tana.rb`), which `tana serve` and `Rackup::Handler::Tana` load automatically when present:

```ruby
Tana.configure do |config|
  config.mode = :reactor
  config.workers = 4
end
```

## Guides

* [Protocols](guides/protocols.md) covers HTTP/1.1, HTTP/2, WebSockets, Server-Sent Events, protocol selection flags, and ALPN behavior.
* [Rack, Rails, and Action Cable](guides/rails.md) covers serving Rack 3 and Rails apps, `rails server -u tana`, Action Cable integration, and Rack full hijack.
* [Concurrency and tuning](guides/concurrency.md) compares the thread pool and fiber reactor, explains worker clusters, preloading, fork hooks, and worker recycling, and shows how to use `tana tune`.
* [Deployment](guides/deployment.md) covers running Tana behind HAProxy, nginx, or Caddy, configuring direct TLS 1.3 (including SNI, mTLS, and PROXY protocol v2), static files, `X-Sendfile`, asset caching, and gzip compression.
* [Operations](guides/operations.md) covers zero-downtime restarts (`SIGUSR1`, `SIGUSR2`, `SIGTERM`), live TLS reloads (`SIGHUP`), `tana ctl`, `tana health`, Prometheus and JSON metrics, access logs, and systemd integration.

## Reference

* [CLI reference](reference/cli.md) documents `tana serve`, `tana health`, `tana tune`, `tana ctl`, environment variables, and exit codes.
* [Configuration reference](reference/configuration.md) lists every attribute and default on `Tana::Server::Config`, along with resource limits and backpressure budgets.
* [Native API and Spinel](reference/native_api.md) documents writing native Tana apps (`Tana.app`, `Tana::Request`, `Tana::Response`, forms, file uploads, `send_file`, `Tana::SSE`, `Tana::WebSocket`, trailers, and Spinel compilation).

## Protocol policies

* [Policy index](policy/index.md) lists every parser, protocol, adapter, and deployment policy document, along with a complete index of Tana rule ids.

## Development

* [Testing](development/testing.md) covers unit, integration, framework, browser, and protocol conformance suites (`h2spec`, Autobahn, and `rack-proof`).
* [Benchmarks and profiling](development/benchmarks.md) covers allocation profiling, throughput and latency benchmarks, and the live-operations soak runner.
