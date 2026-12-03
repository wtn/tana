# CLI reference

The `tana` executable (`exe/tana`) provides four subcommands: `serve`, `health`, `tune`, and `ctl`. Invalid flags print usage to stderr and exit with status `2`.

## `tana serve FILE [options]`

Starts Tana serving `FILE`. Files ending in `.ru` are built with `Tana::Rack::Builder` and wrapped in `Tana::Rack::Adapter` without requiring the `rack` gem. Other Ruby files are loaded directly to set `Tana.app` and optionally configure `Tana.config`. When `--config` is omitted, Tana loads `config/tana.rb` automatically if present.

### Listeners and protocols

| Option | Description |
|---|---|
| `--listen ADDRESS` | Add a listener (`unix:PATH`, `fd://N`, `HOST:PORT`, or `[ADDRESS]:PORT`). Repeatable. |
| `--unix PATH` | Shorthand for `--listen unix:PATH`. |
| `--unix-mode MODE` | Octal permissions for UNIX data sockets created by Tana (default `0600`). Control sockets always use `0600`. |
| `--port PORT` | Bind a TCP listener on `PORT` (defaults to `PORT` env var or `9292` when no listeners or systemd FDs are given). |
| `--host HOST` | Bind address for `--port` (default `127.0.0.1`; accepts bare `::1` or `[::1]`). |
| `--reuse-port` | Enable `SO_REUSEPORT` on TCP listeners. |
| `--h1` | Serve HTTP/1.1 and HTTP/1.0 (combine with `--h2c` or `--h2` to serve both). |
| `--h2c` | Serve cleartext HTTP/2. |
| `--h2` | Serve HTTP/2 over TLS (requires `--tls-cert` and `--tls-key` on TCP listeners). |
| `--h1-websocket` | Serve HTTP/2, plus HTTP/1.1 for WebSocket upgrades only (`426` for other HTTP/1.x requests). |

### Concurrency and workers

| Option | Description |
|---|---|
| `--reactor` | Run the single-threaded CRuby fiber reactor. |
| `--threads COUNT` | Maximum application threads in threaded mode (defaults to `RAILS_MAX_THREADS` or `16`). |
| `--workers COUNT` | Fork `COUNT` worker processes under a supervisor (defaults to `WEB_CONCURRENCY` or `1`). |
| `--preload` | Load `FILE` in the supervisor before forking workers. |
| `--config PATH` | Load a Ruby configuration file. |
| `--worker-max-requests COUNT` | Recycle workers after roughly `COUNT` requests, staggered across worker slots. |
| `--worker-max-rss-mb MB` | Recycle workers whose RSS exceeds `MB` megabytes. |
| `--timeslice MS` | Set `RUBY_THREAD_TIMESLICE` on threaded CRuby startup when unset (default `10`; `0` leaves unset). |
| `--no-yjit` | Keep Ruby's initial YJIT state instead of enabling YJIT automatically when available. |
| `--lint` | Wrap a `.ru` Rack application in `Rack::Lint` (requires the `rack` gem). |

### TLS and reverse proxies

| Option | Description |
|---|---|
| `--tls-cert PEM` | Server certificate and intermediate chain in PEM format (enables TLS 1.3 on TCP listeners). |
| `--tls-key PEM` | Server private key in PEM format (required with `--tls-cert`). |
| `--tls-client-ca PEM` | Require client certificates signed by a CA in `PEM` (mTLS). |
| `--tls-client-cert PEM` | Pin client public certificates in `PEM` (alone or alongside `--tls-client-ca`). |
| `--proxy-protocol` | Expect a PROXY protocol v2 header before TLS handshakes on TLS listeners. |
| `--redirect-http PORT` | Open an HTTP listener on `PORT` that redirects plain HTTP requests to HTTPS (requires TLS). |
| `--trust-proxy ADDRESS` | Trust forwarding headers from `ADDRESS` (IP, CIDR, `unix`, or `tls`). Repeatable. |
| `--proxy-header NAME` | Forwarding header family: `forwarded` or `x-forwarded-for` (required with `--trust-proxy`). |
| `--proxy-scheme` | Trust the forwarded scheme from the selected proxy header family. |
| `--proxy-host` | Trust the forwarded host from the selected proxy header family. |

### Static files, compression, and operations

| Option | Description |
|---|---|
| `--public DIR` | Serve static files from `DIR` before calling the application. |
| `--public-prefix PATH` | With `--public DIR`, restrict static lookups to a URL prefix such as `/assets/` (include leading and trailing slashes). |
| `--x-sendfile` | Honor `X-Sendfile` response headers without path confinement. |
| `--x-sendfile-root DIR` | Honor `X-Sendfile` response headers and confine resolved paths to `DIR`. |
| `--asset-cache-mb MB` | Enable an in-memory LRU cache of `MB` megabytes for `Cache-Control: public` responses. |
| `--compress` | Enable dynamic gzip compression for buffered responses. |
| `--health-path PATH` | Answer `PATH` on the reader thread with `200`, or `503` while draining or stuck. |
| `--metrics-path PATH` | Serve Prometheus or JSON metrics on `PATH` for local non-proxy peers. |
| `--pidfile PATH` | Write the server or supervisor PID to `PATH` and remove it on clean exit. |
| `--control-unix PATH` | Open a local UNIX control socket (mode `0600`) for `tana ctl`. |
| `--access-log` | Enable access logging to stdout. |
| `--access-log-format FORMAT` | Set access log format (`logfmt` or `json`; implies `--access-log`). |
| `--access-log-query` | Include query strings in access logs (`--access-log-no-query` omits them). |
| `--notify-file PATH` | Append systemd readiness lines (`READY=1`, `WATCHDOG=1`, and `STOPPING=1`) to `PATH`. |

### Environment variables

* `PORT`: default TCP port when no listener flags or systemd descriptors are passed (fallback `9292`).
* `WEB_CONCURRENCY`: default worker count when `--workers` and `config.workers` are unset.
* `RAILS_MAX_THREADS`: default `max_threads` when `--threads` and `config.max_threads` remain at defaults.
* `RUBY_THREAD_TIMESLICE`: set to `10` automatically on threaded CRuby startup unless already set or overridden by `--timeslice`.
* `RUBY_YJIT_ENABLE`: when present, defers YJIT activation to Ruby's built-in flag handling.
* `RUBYOPT`: `serve` and `tune` honor explicit YJIT opt-outs (`--disable-yjit`, `--disable=yjit`, and `--yjit-disable`).
* `NOTIFY_SOCKET` and `WATCHDOG_USEC`: systemd readiness socket and watchdog interval.
* `LISTEN_FDS` and `LISTEN_PID`: systemd socket activation descriptors.

## `tana health [options]`

Sends one `GET` probe to a running server and exits `0` for status `200`, `1` for any error or non-200 status, and `2` for invalid flags.

| Option | Description |
|---|---|
| `--unix PATH` | Connect to a UNIX socket. |
| `--port PORT` | Connect to TCP `PORT` (paired with `--host`). |
| `--host HOST` | Target TCP host (default `127.0.0.1`). |
| `--h1` | Probe over HTTP/1.1 (default is HTTP/2). |
| `--h2` | Connect over TLS 1.3 with ALPN `h2`. |
| `--h2c` | Connect over cleartext HTTP/2. |
| `--tls` | Connect over TLS 1.3 (ALPN `h2`, or `http/1.1` when paired with `--h1`). |
| `--tls-ca PEM` | Verify the server certificate against `PEM`. |
| `--tls-sni HOST` | Set the TLS SNI hostname and `Host` header. |
| `--tls-insecure` | Skip TLS certificate verification. |
| `--path PATH` | Request path (default `/up`). |
| `--timeout SECONDS` | Overall probe deadline in seconds (default `2`). |

## `tana tune FILE [options]`

Benchmarks `FILE` across candidate thread-pool, fiber reactor, and cluster settings over a local UNIX socket and prints a recommended `config/tana.rb` snippet.

| Option | Description |
|---|---|
| `--path PATH` | Request path to benchmark (repeatable; default `/`). |
| `--header "NAME: VALUE"` | Extra request header (repeatable). |
| `--concurrency COUNT` | Concurrent in-flight requests (default `16`). |
| `--duration SECONDS` | Measurement window per candidate run in seconds (default `2`). |
| `--runs COUNT` | Runs per candidate used to compute medians (default `1`). |
| `--h1` | Benchmark over HTTP/1.1 (default is `--h2c`). |
| `--h2c` | Benchmark over cleartext HTTP/2. |
| `--max-workers COUNT` | Cap candidate worker counts. |
| `--max-rss-mb MB` | Reject candidates whose RSS exceeds `MB` (`0` disables). |
| `--max-p99-ms MS` | Reject candidates whose p99 latency exceeds `MS` milliseconds (`0` disables). |
| `--min-samples COUNT` | Require at least `COUNT` completed requests per candidate (`0` disables). |
| `--write PATH` | Write the recommended `Tana.configure` block to `PATH`. |
| `--lint` | Wrap a `.ru` application in `Rack::Lint` (requires the `rack` gem). |
| `--no-yjit` | Keep Ruby's initial YJIT state for each candidate. |

## `tana ctl --unix PATH ACTION`

Sends a command over `--control-unix PATH`, prints the JSON reply to stdout, and exits `0` when `"ok":true` or `1` otherwise.

| Action | Description |
|---|---|
| `status` | Report PID and health (single process) or live and configured worker counts (cluster). |
| `stats` | Report live metrics and event counters (aggregated across workers in cluster mode). |
| `restart` | Trigger a rolling worker restart (cluster mode only). |
| `reload` | Reload TLS certificates and keys from disk. |
| `threads` | Dump live thread backtraces to stderr. |
| `stop` | Start graceful drain and shutdown. |
