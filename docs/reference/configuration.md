# Configuration reference

`Tana.configure` yields `Tana.config`, an instance of `Tana::Server::Config` (`lib/tana/server/config.rb`). Put shared settings in `config/tana.rb` (loaded automatically by `tana serve` and `Rackup::Handler::Tana`) or pass `--config PATH`. Command-line flags take precedence over file settings.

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
| `mode` | `:threaded` | Execution mode on CRuby: `:threaded` or `:reactor` (sets `reactor`). |
| `reactor` | `false` | Boolean backing `mode`. |
| `selector` | `:auto` | Reactor I/O backend: `:auto` (`io-event` when installed, else `IO.select`), `:io_event`, or `:select`. |
| `workers` | `1` | Number of forked worker processes in cluster mode. |
| `preload` | `false` | Load the application in the supervisor before forking workers. |
| `before_fork` | `nil` | Callable invoked (`call()`) in the supervisor before forking workers. |
| `after_fork` | `nil` | Callable invoked (`call(worker_index)`) inside each forked worker. |
| `worker_max_requests` | `0` | Recycle each worker after roughly this many requests (0 disables). |
| `worker_max_rss_mb` | `0` | Recycle a worker when RSS exceeds this many megabytes (0 disables). |
| `protocol` | `nil` | Explicit protocol selection: `:h1`, `:h2` (`:h2c`), `:both`, `:h1_websocket`, or `nil` for mode defaults. |
| `http1` | `false` | When `protocol` is `nil`, enables HTTP/1.1 alongside HTTP/2 in threaded mode. |
| `http1_websocket` | `false` | When `protocol` is `nil`, enables HTTP/1.1 WebSocket upgrades alongside HTTP/2. |

## Threads, queues, and connections

| Attribute | Default | Description |
|---|---|---|
| `max_threads` | `16` | Maximum concurrent app requests in threaded mode. |
| `app_priority` | `-3` | `Thread#priority` while executing app code (`-3` to `0`) so CRuby yields sooner to reader threads. |
| `max_queue` | `64` | Maximum requests waiting for a free worker thread. |
| `queue_timeout` | `5.0` | Seconds a request may wait in the queue before receiving `REFUSED_STREAM`. |
| `max_connections` | `4096` | Maximum open connections across listeners (`0` disables the cap). |
| `max_connections_per_address` | Half of `max_connections` | Maximum connections per IPv4 address or IPv6 `/64` before HTTP forwarding headers are read. Zero disables the share. The default is zero for global limits below four. |
| `max_handshakes` | `256` | Maximum concurrent TLS handshakes per listener. |
| `max_handshakes_per_address` | `32` | Maximum concurrent TLS handshakes per IPv4 address or IPv6 `/64` (`0` disables). |
| `max_active_requests` | `8192` | Maximum concurrent HTTP/2 app requests in reactor mode. Extra streams receive `REFUSED_STREAM` and count as `refused.active`. |
| `max_active_requests_per_address` | Half of `max_active_requests` | Maximum such requests per client IPv4 address or IPv6 `/64`. Zero disables the share. |
| `max_tunnels` | `1024` | Maximum concurrent WebSocket or extended `CONNECT` tunnels. |
| `max_tunnels_per_address` | Half of `max_tunnels` | Maximum tunnels per client IPv4 address or IPv6 `/64`. Zero disables the share. The default is zero for global limits below four. |
| `tunnel_retry_after` | `0` | `Retry-After` seconds on `503` tunnel refusals (`0` omits the header). |

## HTTP/2, buffers, and body limits

| Attribute | Default | Description |
|---|---|---|
| `max_concurrent_streams` | `100` | Advertised HTTP/2 `SETTINGS_MAX_CONCURRENT_STREAMS`. |
| `initial_window_size` | `1_048_576` | Initial per-stream HTTP/2 receive window in bytes (1 MiB). |
| `connection_window_size` | `4_194_304` | Connection-level HTTP/2 receive window in bytes (4 MiB). |
| `max_header_list_size` | `65_536` | Maximum decoded HTTP/2 header list size and HTTP/1 head limit in bytes (64 KiB). |
| `body_buffer_limit` | `1_048_576` | Request body bytes held in memory before spooling to disk, or dispatching when `stream_request_bodies` is enabled (1 MiB). |
| `connection_header_budget` | `1_048_576` | Estimated header storage for HTTP/2 requests of one client that wait for bodies on one connection (1 MiB). |
| `max_buffered_header_bytes` | `67_108_864` | Estimated header storage for requests waiting for bodies across the server (64 MiB). |
| `max_buffered_header_bytes_per_address` | `4_194_304` | Estimated header storage for requests waiting for bodies per IPv4 address or IPv6 `/64` (4 MiB). Zero disables the per-address limit. |
| `max_running_header_bytes` | `268_435_456` | Estimated header storage for complete requests that wait for or run the app (256 MiB). |
| `max_running_header_bytes_per_address` | `33_554_432` | The same bytes per IPv4 address or IPv6 `/64` (32 MiB). Zero disables the per-address limit. |
| `max_buffered_body_bytes` | `268_435_456` | Shared HTTP/1 and HTTP/2 in-memory body buffer budget per server in bytes (256 MiB). |
| `max_buffered_body_bytes_per_address` | `134_217_728` | Concurrent in-memory body bytes per IPv4 address or IPv6 `/64` on one server (128 MiB). Zero disables the per-address limit. |
| `max_buffered_response_bytes` | `268_435_456` | Response bytes held per server for clients that have not read them (256 MiB). Zero keeps app threads waiting for slow clients. |
| `max_buffered_response_bytes_per_address` | `67_108_864` | The same bytes per IPv4 address or IPv6 `/64` (64 MiB). Zero disables the per-address limit. |
| `max_spooled_body_bytes` | `268_435_456` | Shared disk spool budget per server for request bodies larger than `body_buffer_limit` (256 MiB). Zero rejects bodies requiring disk storage with 503. |
| `max_spooled_body_bytes_per_address` | `134_217_728` | Concurrent disk spool bytes per IPv4 address or IPv6 `/64` on one server (128 MiB). Zero disables the per-address limit. |
| `stream_request_bodies` | `false` | Dispatch requests once body bytes pass `body_buffer_limit` instead of spooling the full body before taking an app thread. |
| `max_body_size` | `104_857_600` | Maximum body bytes for a single request (100 MiB; larger bodies get `413`). |
| `output_high_water` | `1_048_576` | Per-connection queued outbound bytes above which writers wait (1 MiB). |
| `stream_output_budget` | `262_144` | Per-stream engine output budget in bytes (256 KiB; `0` disables). |
| `send_buffer_size` | `262_144` | Socket `SO_SNDBUF` target in bytes (256 KiB; `0` keeps OS default). |
| `tunnel_max_pending_bytes` | `1_048_576` | Outbox cap for `WebSocket::Connection#enqueue` before slow-consumer close (1 MiB). |

## Timeouts and health

| Attribute | Default | Description |
|---|---|---|
| `preface_timeout` | `10.0` | Seconds allowed for TLS handshake, PROXY v2 header, and HTTP/2 preface. |
| `idle_timeout` | `90.0` | Seconds an idle connection with no open streams stays open (set above upstream proxy idle timeout). |
| `ping_interval` | `30.0` | Seconds without input on a connection with open streams before sending HTTP/2 `PING`. |
| `ping_timeout` | `10.0` | Seconds to wait for input after sending HTTP/2 `PING`. |
| `write_timeout` | `30.0` | Output wait budget in seconds (sending 1 KiB restores 1 second up to `write_timeout`). |
| `min_body_rate` | `1024` | Minimum upload rate in bytes per second (`0` disables rate checks). |
| `body_rate_period` | `10.0` | Window in seconds over which `min_body_rate` is measured. |
| `body_timeout` | `300.0` | Total seconds to receive a request body after headers, independent of the minimum rate. Zero disables the total deadline. Tunnels are exempt. |
| `stuck_after` | `60.0` | Seconds without response progress before a running app job marks the server unhealthy. |
| `goaway_delay` | `1.0` | Seconds between initial and final `GOAWAY` frames during graceful drain. |
| `drain_timeout` | `30.0` | Seconds to wait for open requests after the final `GOAWAY` before closing. |
| `linger_timeout` | `1.0` | Seconds to linger after a connection-error `GOAWAY` so the peer can read it. |
| `tunnel_idle_timeout` | `30.0` | Seconds without bytes from a WebSocket peer before sending Ping (`0` disables). |
| `tunnel_pong_timeout` | `10.0` | Seconds to wait for bytes after a WebSocket keepalive Ping. |
| `tunnel_close_timeout` | `5.0` | Seconds to wait for the peer's Close frame during WebSocket close. |

## Proxies, files, compression, and observability

Compression, precompressed files and the asset cache treat `Accept-Encoding` as absent when the combined value exceeds 1,024 bytes or 32 list elements. The byte count includes the comma and space between repeated fields. The asset cache skips responses with content codings outside `gzip`, `br`, `zstd`, `deflate` and `identity`.

| Attribute | Default | Description |
|---|---|---|
| `proxy` | `nil` | `Tana::Server::Proxy` instance configuring trusted proxies and header family. |
| `public_dir` | `nil` | Directory served directly before app routing (`--public`). |
| `public_prefix` | `nil` | Limit static lookups to a decoded URL prefix starting and ending with `/` (requires `public_dir`). The prefix stays in the file path. |
| `x_sendfile` | `false` | Honor `X-Sendfile` response headers (`--x-sendfile`). |
| `x_sendfile_root` | `nil` | Confine `X-Sendfile` resolved paths to this directory (`--x-sendfile-root`). |
| `asset_cache_bytes` | `0` | In-memory LRU cache budget for `Cache-Control: public` responses (`0` disables). |
| `compress` | `false` | Enable on-the-fly gzip compression for buffered dynamic responses (`--compress`). |
| `compress_min_size` | `1024` | Minimum body bytes before dynamic gzip compression applies. |
| `health_path` | `nil` | Built-in health check path (`--health-path`). |
| `metrics_path` | `nil` | Enable the Prometheus/JSON metrics endpoint and latency histograms (`--metrics-path`). |
| `latency_histograms` | `false` | Collect request duration and queue wait histograms without exposing a metrics endpoint. |
| `metrics_dir` | `nil` | Directory used by `Tana::Server::Cluster` for worker metric snapshots. |
| `access_log` | `nil` | `true`, `:json`, `:logfmt`, file path, `IO`, or object responding to `#log(line)`. |
| `access_log_format` | `:logfmt` | Access log format: `:logfmt` or `:json`. |
| `access_log_query` | `false` | Include query strings in access log lines when `true`. |
| `error_handler` | `DEFAULT_ERROR_HANDLER` | Callable (`call(error, context)`) invoked for server errors outside app responses. |

## Resource limits

Several built-in safeguards bound memory and concurrency across both server modes:

* In threaded HTTP/2 mode, each connection may have at most `max_threads - 1` requests running or queued for the pool at once (minimum 1), so one connection cannot take the whole pool. Up to `max_queue` further requests wait on the connection for up to `queue_timeout`. Requests past either limit receive `REFUSED_STREAM`.
* `tana serve`, Rackup and each cluster worker raise the soft descriptor limit (`ulimit -n`) as far as the hard limit allows. When `max_connections` still does not fit with a reserve for app files and sockets, the process lowers `max_connections` and prints a warning. Set `LimitNOFILE` in a systemd unit.
* Both threaded and reactor modes charge output wait time against `write_timeout` across writes within an HTTP/2 stream, an HTTP/1 response, a direct TLS write, or an upgraded connection. Sending 1 KiB restores 1 second of wait budget up to `write_timeout`.
* In threaded HTTP/2, a complete response (`deliver`, or a Rack body with one string) leaves its app thread after 50 ms of waiting for the client, or at once when requests are queued. The connection sends the rest, charged to `max_buffered_response_bytes`, and the server records `response.deferred`. With that budget full, the app thread waits.
* Streamed responses and files keep their app thread. When requests are queued and one client address holds more than a quarter of `max_threads` (at least 1) in such waits, the server ends its responses that move less than 64 KiB per blocked second and records `limit.output_wait`. An address that has used seven eighths of its response budget gets no such second. Clients on several addresses can still hold the pool with slow streams, so put a buffering proxy in front of a public threaded server.
* Threaded HTTP/1 can defer a complete response as soon as a write blocks. Reactor HTTP/1 charges the full string retained during a blocked write to the response budget.
* Blocked HTTP/2 output is charged to `max_buffered_response_bytes` in both modes. The server closes a connection whose output does not fit and records `limit.output`.
* With the response budget full, a client address that holds less than half of what the largest holder has still gets room, up to a quarter above the limit. The largest holder then loses responses of about the same size, recorded as `limit.output`.
* HTTP/2 reserves space for request headers as each head is decoded. The estimate includes 1 KiB per stream, 64 bytes per field and twice the stored field bytes to allow for string capacity. A request that waits for its body counts against `max_buffered_header_bytes`. A complete request, and a request that runs the app, counts against `max_running_header_bytes` until the app returns, also after a reset or a disconnect. Tunnels release the charge when they start. Decoder scratch space, connection buffers and allocator overhead can increase process memory beyond the budget.
* A request above either header budget receives `REFUSED_STREAM` and increments `refused.request`. The server also tracks the decoded list size of these refusals per connection. Exceeding the larger of `connection_header_budget` and `max_header_list_size` in ten seconds triggers `GOAWAY` with `ENHANCE_YOUR_CALM`, except on a connection from a trusted proxy.
* Two addresses can fill an even global connection or tunnel limit under the default shares. Connection admission happens before HTTP forwarding fields are available. Connections from the same HTTP proxy share an allowance, including trusted proxies. Set `max_connections_per_address` to match the upstream connection pool or use zero to keep only the global cap. Tunnel admission can use the forwarded client address from a trusted proxy.
* HTTP/1 and HTTP/2 in-memory request body buffers share `max_buffered_body_bytes` (default 256 MiB) per server (HTTP/2 includes 64 bytes of overhead per chunk). Current reservations appear in `body_buffered_bytes` (`tana_body_buffered_bytes`). The same address rules apply to memory and disk. Exceeding either memory limit cancels the HTTP/2 stream or answers HTTP/1 with `503` and records `limit.body_buffer`.
* Request bodies exceeding `body_buffer_limit` spool to unlinked temporary files before taking an app thread (unless `stream_request_bodies` is `true` or `body_buffer_limit` is `0`), sharing `max_spooled_body_bytes` (default 256 MiB) per server. Current reservations appear in `body_spooled_bytes` (`tana_body_spooled_bytes`); exhausting either spool budget or failing to create, write or rewind the file returns `503` and records `limit.body_spool`.
* `Tana::Rack::Adapter` separately caps concurrent temporary spool files for streamed unknown-length request bodies at `max_spool_bytes` per adapter (default 256 MiB) and `max_spool_bytes_per_address` per client address (default 128 MiB, `0` disables), returning `503` and recording `limit.rack_spool` when exhausted. The per-request `max_body_size` cap still applies.
* The server charges the complete spooled body against both disk limits. HTTP/1 and HTTP/2 share the per-address allowance. The server releases the charge when the spool closes. See [deployment policy](../policy/deployment.md#capacity) for proxy handling.
* Per-address TLS handshake limits group IPv6 clients by `/64`. A connection that sends no TLS bytes within 3 seconds is closed. With `max_handshakes` reached, a new connection ends the oldest unfinished handshake that is more than 1 second old, recorded as `evicted.handshake`.
* An unfinished WebSocket message has to arrive at `min_body_rate` over `body_rate_period`, and its bytes above 64 KiB count against `max_buffered_body_bytes`. The server closes the connection with 1008 (`TIMEOUT-MESSAGE`) or 1013 (`LIMIT-MESSAGE-BUFFER`).
* After an HTTP/1 refusal the server reads and drops input for up to `linger_timeout`, so that a client or proxy that still sends gets the response.
* The in-memory asset cache holds at most 32 `Vary` variants per cache key within `asset_cache_bytes`. A request with a `Cache-Control` value longer than 1,024 bytes bypasses the cache.

See [Deployment policy](../policy/deployment.md) for multi-worker budgeting formulas (`DEPLOY-BUDGET`).
