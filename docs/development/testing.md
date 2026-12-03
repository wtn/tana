# Testing

The default suite runs on loopback without external daemons or browsers. Separate tasks cover CLI workloads, integrations, protocol conformance and Spinel compilation.

## Unit tests and lint

Run the default suite and lint checks with Bundler.

```sh
bundle exec rake test
bundle exec rake lint
```

`rake lint` checks every Ruby file in `lib/` to ensure no regular expressions are introduced into the scanners and parsers.

Use `TANA_TEST_VERBOSE=1 rake` to see expected CLI usage, Rackup logs, worker lifecycle messages and Ruby's experimental `IO::Buffer` warning. A failed Rackup or cluster test prints its captured stderr. Unexpected warnings remain visible in the default run.

The default suite runs 500 seeded mutations per parser target and replays saved inputs. Use the following tasks for longer runs.

| Task | Covers |
|---|---|
| `bundle exec rake test:cli` | CLI startup, protocol selection, cluster reloads, tuning workloads and a locally installed gem |
| `bundle exec rake test:fuzz` | 10,000 seeded mutations per target and saved inputs |
| `bundle exec rake test:isolated` | Each default test file in a separate Ruby process |
| `bundle exec rake test:cli:isolated` | Each CLI test file in a separate Ruby process |

### Dependency profiles

Run `BUNDLE_WITH=io_event bundle install` and `BUNDLE_WITH=io_event bundle exec rake test` to include the optional scheduler. The shared tests exercise WebSockets, HTTP/2 stream cancellation and SSE drain on both protocols with threads, `IO.select` and `io-event`.

CI runs the default suite twice per Ruby branch and OS. The default profile uses Ruby's default JSON, StringIO and Prism gems. The latest profile resolves compatible releases from a fresh lockfile and enables `io-event`. To reproduce a profile locally with an independent lockfile, choose `default` or `latest` in the subshell.

```sh
(
  export TANA_TEST_GEMS=default
  mkdir -p tmp
  export BUNDLE_GEMFILE="$PWD/tmp/$TANA_TEST_GEMS.gemfile"
  echo 'eval_gemfile "../Gemfile"' > "$BUNDLE_GEMFILE"
  unset BUNDLE_WITH
  if [ "$TANA_TEST_GEMS" = latest ]; then export BUNDLE_WITH=io_event; fi
  bundle install
  bundle exec rake test
)
```

## Integration and protocol suites

All integration tasks live under the `test:` namespace in [Rakefile](../../Rakefile) and skip cases when an external binary (such as HAProxy, nginx, Caddy, `h2spec`, or Autobahn) is not installed:

| Task | Covers |
|---|---|
| `bundle exec rake test:proxies` | HAProxy, nginx, Caddy, TLS upstreams, HTTP/1 hijack proxies, and live reload failover |
| `bundle exec rake test:interop` | General HTTP/2 interoperability and gRPC |
| `bundle exec rake test:rails` | Rails 8 integration, Active Record pooling, production `force_ssl` + Propshaft, and Action Cable |
| `bundle exec rake test:h2spec` | `h2spec` HTTP/2 conformance suite (see [Connection policy](../policy/connection.md)) |
| `bundle exec rake test:autobahn` | Autobahn WebSocket conformance suite (see [WebSocket policy](../policy/websocket.md)) |
| `bundle exec rake test:rack_proof` | `rack-proof` HTTP/1.1 and HTTP/2 differential oracle checks |
| `bundle exec rake test:throughput` | Throughput regression checks |
| `bundle exec rake test:integration` | All `test/integration/test_*.rb` suites together |
| `bundle exec rake test:all` | Default suite, CLI workloads, full mutation runs and integration suites |

## Framework and HTTP client suites

The live framework suites run plain Rack 3, Rails 8, Sinatra 4, Grape 4, and Hanami 3 apps through `tana serve config.ru`. Each app keeps its own Gemfile under `test/integration/frameworks/`.

```sh
bundle exec rake frameworks:install
bundle exec rake test:frameworks
bundle exec rake test:clients
```

`frameworks:install` reuses locally installed gems first and installs missing dependencies under `tmp/frameworks/gems`, allowing the tests to resolve dependencies offline. Check the skip count if gems, nginx, or nginx HTTP/2 upstream support are missing on your machine.

`test:frameworks` enables `--lint` for both direct and proxied requests:

* Direct tests run HTTP/1.1 and HTTP/2 over cleartext and verified TLS on both the threaded server and the reactor, using four concurrent clients to check request isolation.
* Proxy tests run both server modes with two workers behind nginx (HTTP/1.1 from client to nginx, and HTTP/1.1 or cleartext HTTP/2 from nginx to Tana).
* Each app exercises routing, cookies, JSON, form data, binary multipart uploads, streamed responses, and recovery after application errors, verifying body closure before `rack.response_finished` and cleanup of multipart and spool files.

Hanami wraps inputs that lack `rewind`. With Rack 3.2, that wrapper's temporary file can remain open until garbage collection, so the single-process Hanami tests check wrapper cleanup after GC while upload cleanup runs before GC.

`test:clients` exercises curl (with HTTP/2 support), `Net::HTTP`, Faraday (`Net::HTTP` adapter), EventMachine (`em-http-request`), and `async-http` against HTTP/1.1 and HTTP/2 with `--lint` enabled. It verifies reported protocol and scheme, Rails Metal and `ActionController::Live` SSE streaming, and multiplexed HTTP/2 WebSocket echo alongside concurrent requests.

## Browser tests

`bundle exec rake test:browsers` drives Chrome, Firefox, and Safari Technology Preview over loopback TLS (HTTP/1.1 and HTTP/2) against both the threaded server and the reactor. Chrome and Firefox run headless; Safari Technology Preview requires macOS with WebDriver automation enabled.

```sh
bundle exec rake test:browsers
TANA_BROWSER=chrome,firefox TANA_MODE=reactor bundle exec rake test:browsers
TANA_BROWSER=safari_tp TANA_MODE=threaded bundle exec rake test:browsers
```

Both environment filters accept comma-separated values. A missing browser or driver fails the selected tests (Selenium Manager may download drivers on the first run). The browser suite runs separately from `rake test` and `rake test:all`.

Browser checks cover native and Rack request handling, forms, multipart uploads, redirects, cookies, WebSocket echo, CORS preflight, byte ranges, conditional requests, download headers, MIME enforcement, Server-Sent Events, cancellation, and connection reuse.

## Spinel compilation check

Run `bundle exec rake spinel` (executing `test/spinel/report.rb`) to compile the Spinel drivers under `test/spinel/` and report any widened type slots.
