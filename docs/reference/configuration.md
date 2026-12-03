# Configuration reference

`Tana.configure` yields `Tana.config`, an instance of `Tana::Server::Config` (`lib/tana/server/config.rb`). Store shared settings in `config/tana.rb` (loaded automatically by `tana serve` and `Rackup::Handler::Tana`) or pass `--config PATH`. Command-line flags override file settings.

```ruby
Tana.configure do |config|
  config.mode = :reactor
  config.workers = 4
  config.protocol = :both
  config.health_path = "/up"
end
```

## Mode, cluster, and protocols

| Attribute | Default | Description |
|---|---|---|
| `mode` | `:threaded` | Execution mode on CRuby: `:threaded` or `:reactor` (updates `reactor`). |
| `reactor` | `false` | Boolean backing `mode`. |
| `selector` | `:auto` | Reactor I/O backend: `:auto` (`io-event` when installed, else `IO.select`), `:io_event`, or `:select`. |
| `workers` | `1` | Number of forked worker processes in cluster mode. |
| `preload` | `false` | Load the application in the supervisor before forking workers. |
| `before_fork` | `nil` | Callable (`call()`) invoked in the supervisor before forking workers. |
| `after_fork` | `nil` | Callable (`call(worker_index)`) invoked inside each forked worker. |
| `worker_max_requests` | `0` | Recycle each worker after roughly this many requests (`0` disables). |
| `worker_max_rss_mb` | `0` | Recycle a worker when RSS exceeds this many megabytes (`0` disables). |
| `protocol` | `nil` | Explicit protocol choice: `:h1`, `:h2` (`:h2c`), `:both`, `:h1_websocket`, or `nil` for mode defaults. |
| `http1` | `false` | When `protocol` is `nil`, enables HTTP/1.1 alongside HTTP/2 in threaded mode. |
| `http1_websocket` | `false` | When `protocol` is `nil`, enables HTTP/1.1 WebSocket upgrades alongside HTTP/2. |

## Threads, queues, and connections

| Attribute | Default | Description |
|---|---|---|
| `max_threads` | `16` | Maximum concurrent application threads in threaded mode. |
| `app_priority` | `-3` | `Thread#priority` (`-3` to `0`) while running application code so reader threads stay responsive. |
| `max_queue` | `64` | Maximum requests queued per connection waiting for a worker thread. |
| `queue_timeout` | `5.0` | Seconds a queued request waits before receiving `REFUSED_STREAM`. |
| `max_connections` | `4096` | Maximum open connections across listeners (`0` disables). |
| `max_connections_per_address` | Half of `max_connections` | Pre-HTTP connection cap per IPv4 address or IPv6 `/64` (`0` disables; defaults to `0` when `max_connections < 4`). |
| `max_handshakes` | `256` | Maximum concurrent TLS handshakes per listener. |
| `max_handshakes_per_address` | `32` | Maximum concurrent TLS handshakes per IPv4 address or IPv6 `/64` (`0` disables). |
| `max_active_requests` | `8192` | Maximum concurrent HTTP/2 application requests in reactor mode (excess streams get `REFUSED_STREAM` and increment `refused.active`). |
| `max_active_requests_per_address` | Half of `max_active_requests` | Per-address cap (IPv4 or IPv6 `/64`) on active reactor HTTP/2 requests (`0` disables). |
| `max_tunnels` | `1024` | Maximum concurrent WebSocket or extended `CONNECT` tunnels. |
| `max_tunnels_per_address` | Half of `max_tunnels` | Per-address cap (IPv4 or IPv6 `/64`) on concurrent tunnels (`0` disables; defaults to `0` when `max_tunnels < 4`). |
| `tunnel_retry_after` | `0` | `Retry-After` seconds sent on `503` tunnel refusals (`0` omits the header). |

## HTTP/2, buffers, and body limits

| Attribute | Default | Description |
|---|---|---|
| `max_concurrent_streams` | `100` | Advertised HTTP/2 `SETTINGS_MAX_CONCURRENT_STREAMS`. |
| `initial_window_size` | `1_048_576` | Initial per-stream HTTP/2 receive window in bytes (1 MiB). |
| `connection_window_size` | `4_194_304` | Connection-level HTTP/2 receive window in bytes (4 MiB). |
| `max_header_list_size` | `65_536` | Maximum decoded HTTP/2 header list and HTTP/1 request head size in bytes (64 KiB). |
| `body_buffer_limit` | `1_048_576` | Request body bytes held in memory before spooling to disk, or dispatching when `stream_request_bodies` is `true` (1 MiB). |
| `connection_header_budget` | `1_048_576` | Estimated header memory cap per HTTP/2 connection for requests awaiting bodies (1 MiB). |
| `max_buffered_header_bytes` | `67_108_864` | Server-wide estimated header budget for requests awaiting bodies (64 MiB). |
| `max_buffered_header_bytes_per_address` | `4_194_304` | Per-address share (IPv4 or IPv6 `/64`) of `max_buffered_header_bytes` (4 MiB; `0` disables). |
| `max_running_header_bytes` | `268_435_456` | Server-wide estimated header budget for queued and running requests (256 MiB). |
| `max_running_header_bytes_per_address` | `33_554_432` | Per-address share (IPv4 or IPv6 `/64`) of `max_running_header_bytes` (32 MiB; `0` disables). |
| `max_buffered_body_bytes` | `268_435_456` | Server-wide in-memory request body budget across HTTP/1 and HTTP/2 (256 MiB). |
| `max_buffered_body_bytes_per_address` | `134_217_728` | Per-address share (IPv4 or IPv6 `/64`) of `max_buffered_body_bytes` (128 MiB; `0` disables). |
| `max_buffered_response_bytes` | `268_435_456` | Server-wide budget for unread outbound response bytes (256 MiB; `0` keeps app threads waiting on slow clients). |
| `max_buffered_response_bytes_per_address` | `67_108_864` | Per-address share (IPv4 or IPv6 `/64`) of `max_buffered_response_bytes` (64 MiB; `0` disables). |
| `max_spooled_body_bytes` | `268_435_456` | Server-wide disk spool budget for request bodies above `body_buffer_limit` (256 MiB; `0` rejects disk spooling with `503`). |
| `max_spooled_body_bytes_per_address` | `134_217_728` | Per-address share (IPv4 or IPv6 `/64`) of `max_spooled_body_bytes` (128 MiB; `0` disables). |
| `stream_request_bodies` | `false` | Dispatch requests once body bytes pass `body_buffer_limit` instead of spooling the full upload first. |
| `max_body_size` | `104_857_600` | Maximum body size per request in bytes (100 MiB; larger requests receive `413`). |
| `output_high_water` | `1_048_576` | Per-connection queued outbound bytes above which writers wait (1 MiB). |
| `stream_output_budget` | `262_144` | Per-stream engine output budget in bytes (256 KiB; `0` disables). |
| `send_buffer_size` | `262_144` | Socket `SO_SNDBUF` target in bytes (256 KiB; `0` keeps OS default). |
| `tunnel_max_pending_bytes` | `1_048_576` | Outbox cap for `WebSocket::Connection#enqueue` before slow-consumer closure (1 MiB). |

## Timeouts and health

| Attribute | Default | Description |
|---|---|---|
| `preface_timeout` | `10.0` | Seconds allowed for TLS handshake, PROXY v2 header, and HTTP/2 preface. |
| `idle_timeout` | `90.0` | Seconds an idle connection with no open streams stays open (set above upstream proxy idle timeout). |
| `ping_interval` | `30.0` | Seconds without input on an active HTTP/2 connection before sending `PING`. |
| `ping_timeout` | `10.0` | Seconds to wait for input after sending an HTTP/2 `PING`. |
| `write_timeout` | `30.0` | Output wait budget in seconds (sending 1 KiB restores 1 second up to `write_timeout`). |
| `min_body_rate` | `1024` | Minimum upload rate in bytes per second (`0` disables rate checks). |
| `body_rate_period` | `10.0` | Rolling window in seconds over which `min_body_rate` is measured. |
| `body_timeout` | `300.0` | Total seconds allowed to receive a request body after headers (`0` disables; tunnels are exempt). |
| `stuck_after` | `60.0` | Seconds without response progress before a running request marks health checks `503`. |
| `goaway_delay` | `1.0` | Seconds between initial and final `GOAWAY` frames during graceful drain. |
| `drain_timeout` | `30.0` | Seconds to wait for open requests after the final `GOAWAY` before closing. |
| `linger_timeout` | `1.0` | Seconds to read and discard input after a connection-error `GOAWAY` or HTTP/1 refusal. |
| `tunnel_idle_timeout` | `30.0` | Seconds without client bytes on a WebSocket before sending a Ping (`0` disables). |
| `tunnel_pong_timeout` | `10.0` | Seconds to wait for bytes after a WebSocket keepalive Ping. |
| `tunnel_close_timeout` | `5.0` | Seconds to wait for the peer's Close frame during WebSocket shutdown. |

## Proxies, files, compression, and observability

Compression, precompressed sidecars, and the asset cache treat `Accept-Encoding` as absent when the joined header exceeds 1,024 bytes or 32 elements. The asset cache stores only `gzip`, `br`, `zstd`, `deflate`, and `identity` content codings.

| Attribute | Default | Description |
|---|---|---|
| `proxy` | `nil` | `Tana::Server::Proxy` instance configuring trusted proxies and header family. |
| `public_dir` | `nil` | Static root served before application routing (`--public`). |
| `public_prefix` | `nil` | URL prefix (starting and ending with `/`) restricting `public_dir` lookups. |
| `x_sendfile` | `false` | Honor `X-Sendfile` response headers (`--x-sendfile`). |
| `x_sendfile_root` | `nil` | Confine `X-Sendfile` resolved paths to this directory (`--x-sendfile-root`). |
| `asset_cache_bytes` | `0` | In-memory LRU cache budget for `Cache-Control: public` responses (`0` disables). |
| `compress` | `false` | Enable dynamic gzip compression for buffered responses (`--compress`). |
| `compress_min_size` | `1024` | Minimum body bytes required before dynamic gzip compression applies. |
| `health_path` | `nil` | Built-in health check path (`--health-path`). |
| `metrics_path` | `nil` | Prometheus and JSON metrics path; also enables latency histograms (`--metrics-path`). |
| `latency_histograms` | `false` | Collect request duration and queue wait histograms without exposing `metrics_path`. |
| `metrics_dir` | `nil` | Directory used by `Tana::Server::Cluster` for worker metric snapshots. |
| `access_log` | `nil` | `true`, `:json`, `:logfmt`, file path, `IO`, or object responding to `#log(line)`. |
| `access_log_format` | `:logfmt` | Access log format: `:logfmt` or `:json`. |
| `access_log_query` | `false` | Include query strings in access log lines when `true`. |
| `error_handler` | `DEFAULT_ERROR_HANDLER` | Callable (`call(error, context)`) invoked for server errors outside application responses. |

## Resource limits

Tana enforces memory, disk, and concurrency bounds across both execution modes. Per-address budgets group IPv6 peers by `/64` and normalize IPv4-mapped addresses to IPv4.

### Concurrency and file descriptors

* **Thread pool fairness:** In threaded HTTP/2 mode, a single connection can use at most `max_threads - 1` active or pool-queued slots (minimum 1) so one connection cannot monopolize the pool. Up to `max_queue` additional streams wait up to `queue_timeout` before receiving `REFUSED_STREAM`.
* **Descriptor limits:** On startup, `tana serve`, Rackup, and cluster workers raise the soft `NOFILE` limit to the hard ceiling. If `max_connections` still exceeds available descriptors after reserving room for application files and sockets, Tana lowers `max_connections` and logs a warning. Set `LimitNOFILE` in systemd units for high connection counts.
* **Proxy connection shares:** Because `max_connections_per_address` runs before HTTP headers are parsed, all connections from a reverse proxy share one socket-address allowance. Raise `max_connections_per_address` to cover your proxy pool or set it to `0` behind a trusted proxy. By contrast, `max_tunnels_per_address` runs after header parsing and uses the trusted forwarded client address.

### Header and body budgets

* **Header memory:** HTTP/2 estimates header memory as 1 KiB per stream plus 64 bytes per field and twice the stored field bytes. Streams awaiting bodies count against `max_buffered_header_bytes`, while complete or running requests count against `max_running_header_bytes` until the handler returns (even after a client disconnect, though tunnels release the charge once established). Streams exceeding either budget receive `REFUSED_STREAM` (`refused.request`). If refused header bytes on an untrusted connection exceed `max(connection_header_budget, max_header_list_size)` within 10 seconds, Tana sends `GOAWAY` (`ENHANCE_YOUR_CALM`).
* **In-memory and spooled bodies:** HTTP/1 and HTTP/2 request bodies share `max_buffered_body_bytes` (`tana_body_buffered_bytes`), and exhaustion resets the HTTP/2 stream or returns `503` on HTTP/1 (`limit.body_buffer`). Bodies exceeding `body_buffer_limit` spool to unlinked temporary files under `max_spooled_body_bytes` (`tana_body_spooled_bytes`) before taking an app thread unless `stream_request_bodies` is enabled. Exhaustion or file I/O errors return `503` (`limit.body_spool`).
* **Rack streaming spools:** When `stream_request_bodies` is enabled and a request has no known `Content-Length`, `Tana::Rack::Adapter` spools the body under its own `max_spool_bytes` (default 256 MiB) and `max_spool_bytes_per_address` (default 128 MiB) limits, returning `503` (`limit.rack_spool`) when full. See [Deployment policy](../policy/deployment.md#capacity) for multi-worker sizing (`DEPLOY-BUDGET`).

### Output budgets and slow clients

* **Write deadlines:** Both modes charge blocked socket writes against `write_timeout`, restoring 1 second per 1 KiB sent (up to `write_timeout`).
* **Deferred responses:** For complete buffered responses (`deliver` or single-string Rack bodies), threaded HTTP/1 detaches the application thread as soon as a write blocks, and threaded HTTP/2 detaches after 50 ms (or immediately when requests are queued), recording `response.deferred`. Remaining bytes are charged to `max_buffered_response_bytes`, and when that budget is full, the thread waits. Blocked HTTP/2 output and retained reactor HTTP/1 buffers share this budget, and connections that exceed it close (`limit.output`). When the global budget fills, addresses holding less than half of the largest holder's usage may borrow up to 25% extra while evicting responses of equal size from the largest holder (`limit.output`).
* **Slow streams:** Streaming and file responses hold their application thread. When requests are queued and one client address holds more than a quarter of `max_threads` in blocked writes moving under 64 KiB/s (or immediately once the address reaches seven-eighths of its response budget), Tana aborts those responses (`limit.output_wait`). Because distributed slow readers across many addresses can still occupy threads, place a buffering reverse proxy in front of public threaded servers.

### Handshakes, WebSockets, and caching

* **TLS handshakes:** Connections sending no TLS bytes within 3 seconds close. When `max_handshakes` is full, a new connection evicts the oldest unfinished handshake older than 1 second (`evicted.handshake`).
* **WebSocket messages:** Incomplete inbound WebSocket messages must maintain `min_body_rate` over `body_rate_period` (otherwise closing with 1008, `TIMEOUT-MESSAGE`), and message bytes above 64 KiB count against `max_buffered_body_bytes` (closing with 1013, `LIMIT-MESSAGE-BUFFER` on exhaustion).
* **Asset cache:** Each cache key stores up to 32 `Vary` variants within `asset_cache_bytes`. Requests with `Cache-Control` headers longer than 1,024 bytes bypass the cache.
