# Testing

The default test suite runs over loopback without external daemons or browsers. Additional Rake tasks cover CLI workloads, reverse-proxy and framework integrations, protocol conformance, and Spinel compilation.

## Unit tests and lint

Run the default suite and linter with Bundler:

```sh
bundle exec rake test
bundle exec rake lint
```

`rake lint` checks Ruby syntax, rejects trailing whitespace, and verifies that no regular expressions appear under `lib/`.

Set `TANA_TEST_VERBOSE=1` to print expected CLI usage messages, Rackup logs, worker lifecycle output, and Ruby's experimental `IO::Buffer` warning. Failing Rackup or cluster tests print captured stderr automatically, and unexpected warnings remain visible by default.

The default suite runs 500 seeded mutations per parser target and replays saved regression inputs. Use the tasks below for broader runs:

| Task | Covers |
|---|---|
| `bundle exec rake test:cli` | CLI startup, protocol flags, cluster reloads, `tana tune`, and local gem installation. |
| `bundle exec rake test:fuzz` | 10,000 seeded mutations per parser target plus saved regression inputs. |
| `bundle exec rake test:isolated` | Each default test file in its own Ruby process. |
| `bundle exec rake test:cli:isolated` | Each CLI test file in its own Ruby process. |

### Dependency profiles

Run `BUNDLE_WITH=io_event bundle install` and `BUNDLE_WITH=io_event bundle exec rake test` to exercise the optional `io-event` scheduler. Shared server tests cover WebSockets, HTTP/2 stream cancellation, and SSE draining across threaded mode, `IO.select`, and `io-event`.

CI runs the suite twice per Ruby release and OS: `default` uses Ruby's bundled JSON, StringIO, and Prism gems without `io-event`, while `latest` resolves fresh gem releases with `io-event` enabled. To reproduce either profile locally with an isolated lockfile, set `TANA_TEST_GEMS` to `default` or `latest`:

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

Integration tasks live under `test:` in [Rakefile](../../Rakefile) and skip tests automatically when external binaries (HAProxy, nginx, Caddy, `h2spec`, or Autobahn) are unavailable:

| Task | Covers |
|---|---|
| `bundle exec rake test:proxies` | HAProxy, nginx, Caddy, TLS upstreams, HTTP/1 hijack proxies, and live reload failover. |
| `bundle exec rake test:interop` | HTTP/2 interoperability and gRPC. |
| `bundle exec rake test:rails` | Rails 8 integration, Active Record pooling, production `force_ssl` with Propshaft, and Action Cable. |
| `bundle exec rake test:h2spec` | `h2spec` HTTP/2 conformance ([Connection policy](../policy/connection.md)). |
| `bundle exec rake test:autobahn` | Autobahn WebSocket conformance ([WebSocket policy](../policy/websocket.md)). |
| `bundle exec rake test:rack_proof` | `rack-proof` HTTP/1.1 and HTTP/2 differential oracle checks. |
| `bundle exec rake test:throughput` | Throughput regression checks. |
| `bundle exec rake test:integration` | All `test/integration/test_*.rb` suites. |
| `bundle exec rake test:all` | Default unit suite, CLI workloads, full mutation runs, and integration suites. |

## Framework and HTTP client suites

The live framework suite boots Rack 3, Rails 8, Sinatra 4, Grape 4, and Hanami 3 applications via `tana serve config.ru`, using per-framework Gemfiles under `test/integration/frameworks/`:

```sh
bundle exec rake frameworks:install
bundle exec rake test:frameworks
bundle exec rake test:clients
```

`frameworks:install` reuses locally installed gems first and caches missing gems under `tmp/frameworks/gems` so subsequent runs work offline. Check the reported skip count if gems, nginx, or nginx HTTP/2 upstream support are missing.

`test:frameworks` runs with `--lint` enabled across direct and proxied topologies:

* **Direct:** HTTP/1.1 and HTTP/2 over cleartext and verified TLS on both threaded and reactor modes, using four concurrent clients to test request isolation.
* **Proxied:** two-worker clusters in both modes behind nginx (HTTP/1.1 client-to-nginx, and HTTP/1.1 or cleartext HTTP/2 nginx-to-Tana).
* **Workloads:** routing, cookies, JSON, forms, binary multipart uploads, streaming bodies, error recovery, body closure before `rack.response_finished`, and temporary spool cleanup. Because Rack 3.2's input wrapper for non-rewindable inputs in Hanami holds its `Tempfile` until garbage collection, single-process Hanami tests assert wrapper cleanup after GC while verifying upload cleanup beforehand.

`test:clients` runs curl, `Net::HTTP`, Faraday, EventMachine (`em-http-request`), and `async-http` against HTTP/1.1 and HTTP/2 with `--lint`, testing scheme and protocol reporting, Rails Metal and `ActionController::Live` SSE streams, and multiplexed HTTP/2 WebSockets alongside concurrent requests.

## Browser tests

`bundle exec rake test:browsers` drives headless Chrome, headless Firefox, and Safari Technology Preview (macOS with WebDriver enabled) over loopback TLS across HTTP/1.1 and HTTP/2 in both server modes:

```sh
bundle exec rake test:browsers
TANA_BROWSER=chrome,firefox TANA_MODE=reactor bundle exec rake test:browsers
TANA_BROWSER=safari_tp TANA_MODE=threaded bundle exec rake test:browsers
```

`TANA_BROWSER` and `TANA_MODE` accept comma-separated filters. Missing selected browsers or drivers fail the run (Selenium Manager downloads drivers automatically when needed). This suite runs separately from `rake test` and `rake test:all`, covering forms, multipart uploads, redirects, cookies, WebSockets, CORS preflight, byte ranges, conditional requests, downloads, MIME enforcement, SSE, cancellation, and connection reuse.

## Spinel compilation check

Run `bundle exec rake spinel` (`test/spinel/report.rb`) to compile all Spinel drivers under `test/spinel/` and report any widened type slots.
