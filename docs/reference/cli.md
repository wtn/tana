# CLI reference

The `tana` executable (`exe/tana`) provides four subcommands: `serve`, `health`, `tune`, and `ctl`. Invalid arguments print usage to stderr and exit with status `2`.

## `tana serve FILE [options]`

Starts Tana serving `FILE`. If `FILE` ends in `.ru`, it is loaded with `Rack::Builder` and wrapped in `Tana::Rack::Adapter`. Otherwise, `FILE` is loaded as a Ruby file that sets `Tana.app` (and may modify `Tana.config`). If `--config` is not passed, `config/tana.rb` is loaded automatically when present.

### Listeners and protocols

| Option | Description |
|---|---|
| `--listen ADDRESS` | Add a listener (`unix:PATH`, `fd://N`, `HOST:PORT`, or `[ADDRESS]:PORT`). May be repeated. |
| `--unix PATH` | Shorthand for `--listen unix:PATH`. |
| `--unix-mode MODE` | Octal permissions for data sockets Tana creates, default `0600`. The control socket stays at `0600`. |
| `--port PORT` | Add a TCP listener on `PORT` (defaults to `PORT` env var or `9292` when no listeners or systemd FDs are given). |
| `--host HOST` | Bind address for `--port` (defaults to `127.0.0.1`; accepts bare `::1` or `[::1]`). |
| `--reuse-port` | Enable `SO_REUSEPORT` on TCP listeners. |
| `--h1` | Serve HTTP/1.1 and HTTP/1.0 only (combine with `--h2c` or `--h2` to serve both). |
| `--h2c` | Serve cleartext HTTP/2 only. |
| `--h2` | Serve HTTP/2 over TLS (requires `--tls-cert` and `--tls-key` on TCP listeners). |
| `--h1-websocket` | Serve HTTP/2, plus HTTP/1.1 for WebSocket upgrades only (426 for other HTTP/1.x requests). |

### Concurrency and workers

| Option | Description |
|---|---|
| `--reactor` | Run the single-threaded CRuby fiber reactor. |
| `--threads COUNT` | Maximum app threads in threaded mode (defaults to `RAILS_MAX_THREADS` or `16`). |
| `--workers COUNT` | Fork `COUNT` worker processes under a supervisor (defaults to `WEB_CONCURRENCY` or `1`). |
| `--preload` | Load `FILE` in the supervisor before forking workers. |
| `--config PATH` | Load a specific Ruby configuration file. |
| `--worker-max-requests COUNT` | Recycle workers after roughly `COUNT` requests (staggered across slots). |
| `--worker-max-rss-mb MB` | Recycle workers whose RSS exceeds `MB` megabytes. |
| `--timeslice MS` | Set `RUBY_THREAD_TIMESLICE` in threaded mode when unset (default `10`; `0` leaves it unset). |
| `--no-yjit` | Leave YJIT as Ruby started. By default `tana serve` turns YJIT on when Ruby was built with it. |
| `--lint` | Wrap a `.ru` Rack app in `Rack::Lint`. |

### TLS and reverse proxies

| Option | Description |
|---|---|
| `--tls-cert PEM` | Server certificate plus chain in PEM format (enables TLS 1.3 on TCP listeners). |
| `--tls-key PEM` | Private key in PEM format (required with `--tls-cert`). |
| `--tls-client-ca PEM` | Require client certificates signed by a CA in `PEM` (mTLS). |
| `--tls-client-cert PEM` | Pin one or more client public certificates in `PEM` (alone or with `--tls-client-ca`). |
| `--proxy-protocol` | Expect a PROXY protocol v2 header before TLS handshakes on TLS listeners. |
| `--redirect-http PORT` | Start an HTTP listener on `PORT` that redirects plain HTTP to HTTPS (requires TLS). |
| `--trust-proxy ADDRESS` | Trust forwarding headers from `ADDRESS` (IP, CIDR, `unix`, or `tls`). May be repeated. |
| `--proxy-header NAME` | Header family for trusted proxies: `forwarded` or `x-forwarded-for` (required with `--trust-proxy`). |
| `--proxy-scheme` | Read the forwarded scheme from the selected proxy header family. |
| `--proxy-host` | Read the forwarded host from the selected proxy header family. |

### Static files, compression, and operations

| Option | Description |
|---|---|
| `--public DIR` | Serve static files directly from `DIR` before routing to the app. |
| `--public-prefix PATH` | With `--public DIR`, restrict static lookups to a URL subtree such as `/assets/`. Include both slashes. |
| `--x-sendfile` | Honor `X-Sendfile` response headers from the app. |
| `--x-sendfile-root DIR` | Enable `X-Sendfile` and confine resolved paths to `DIR`. |
| `--asset-cache-mb MB` | Enable an in-memory LRU cache of `MB` megabytes for `Cache-Control: public` responses. |
| `--compress` | Enable on-the-fly gzip compression for buffered dynamic responses. |
| `--health-path PATH` | Answer `PATH` on the reader thread with `200` (or `503` while draining or stuck). |
| `--metrics-path PATH` | Expose Prometheus or JSON metrics on `PATH` for local non-proxy peers. |
| `--pidfile PATH` | Write the server or supervisor PID to `PATH` and remove it on clean exit. |
| `--control-unix PATH` | Open a local UNIX control socket (mode `0600`) for `tana ctl`. |
| `--access-log` | Enable access logging to stdout. |
| `--access-log-format FORMAT` | Set access log format (`logfmt` or `json`; implies `--access-log`). |
| `--access-log-query` | Include query strings in access logs (`--access-log-no-query` disables it). |
| `--notify-file PATH` | Append systemd readiness lines (`READY=1`, `WATCHDOG=1`, `STOPPING=1`) to `PATH`. |

### Environment variables

* `PORT`: default TCP port when no listener flags or systemd file descriptors are provided (fallback `9292`).
* `WEB_CONCURRENCY`: default worker count when `--workers` and `config.workers` are unset.
* `RAILS_MAX_THREADS`: default `max_threads` when `--threads` and `config.max_threads` are at their defaults.
* `RUBY_THREAD_TIMESLICE`: set to `10` automatically on CRuby threaded startup unless already present or overridden by `--timeslice`.
* `RUBY_YJIT_ENABLE`: when set to any value, Ruby's own handling of it applies and Tana does not turn YJIT on.
* `RUBYOPT`: `serve` and `tune` respect explicit opt-outs such as `--disable-yjit`, `--disable=yjit` and `--yjit-disable`.
* `NOTIFY_SOCKET` and `WATCHDOG_USEC`: systemd notify socket and watchdog interval.
* `LISTEN_FDS` and `LISTEN_PID`: systemd socket activation descriptors.

## `tana health [options]`

Sends a single `GET` request to a running server's health path and exits `0` for status `200`, `1` for any error or non-200 response, and `2` for invalid flags.

| Option | Description |
|---|---|
| `--unix PATH` | Connect to a UNIX socket. |
| `--port PORT` | Connect to TCP `PORT` (paired with `--host`, default `127.0.0.1`). |
| `--host HOST` | Target TCP host (default `127.0.0.1`). |
| `--h1` | Send HTTP/1.1 (default is HTTP/2). |
| `--h2` | Connect over TLS 1.3 with ALPN `h2`. |
| `--h2c` | Connect over cleartext HTTP/2. |
| `--tls` | Connect over TLS 1.3 (ALPN `h2`, or `http/1.1` with `--h1`). |
| `--tls-ca PEM` | Verify the server certificate against `PEM`. |
| `--tls-sni HOST` | Set TLS SNI hostname and `Host` header. |
| `--tls-insecure` | Skip TLS certificate verification. |
| `--path PATH` | Request path (default `/up`). |
| `--timeout SECONDS` | Overall check deadline in seconds (default `2`). |

## `tana tune FILE [options]`

Benchmarks `FILE` across candidate thread-pool, fiber reactor, and cluster settings on a local UNIX socket and prints a recommended `config/tana.rb` snippet.

| Option | Description |
|---|---|
| `--path PATH` | Request path to benchmark (may be repeated; default `/`). |
| `--header "NAME: VALUE"` | Extra request header (may be repeated). |
| `--concurrency COUNT` | Concurrent requests (default `16`). |
| `--duration SECONDS` | Measurement duration per candidate run (default `2`). |
| `--runs COUNT` | Number of runs per candidate to compute medians (default `1`). |
| `--h1` | Benchmark over HTTP/1.1 (default is `--h2c`). |
| `--h2c` | Benchmark over cleartext HTTP/2. |
| `--max-workers COUNT` | Cap candidate worker counts. |
| `--max-rss-mb MB` | Reject candidates whose RSS exceeds `MB` (0 disables). |
| `--max-p99-ms MS` | Reject candidates whose p99 latency exceeds `MS` milliseconds (0 disables). |
| `--min-samples COUNT` | Require at least `COUNT` completed requests per candidate (0 disables). |
| `--write PATH` | Write the recommended `Tana.configure` block to `PATH`. |
| `--lint` | Wrap a `.ru` app in `Rack::Lint`. |
| `--no-yjit` | Leave YJIT as Ruby started for each candidate, as with `tana serve`. |

## `tana ctl --unix PATH ACTION`

Sends a control command over `--control-unix PATH`, prints the JSON reply to stdout, and exits `0` when `"ok":true` or `1` otherwise.

| Action | Description |
|---|---|
| `status` | Returns PID and health (single process) or live/configured worker counts (cluster). |
| `stats` | Returns live stats and event counters (aggregated across workers in cluster mode). |
| `restart` | Triggers a rolling worker restart (cluster mode only). |
| `reload` | Reloads TLS certificates and keys from disk. |
| `threads` | Writes live thread backtraces to stderr. |
| `stop` | Initiates graceful drain and shutdown. |
