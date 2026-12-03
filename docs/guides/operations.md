# Operations

Tana supports zero-downtime restarts, live TLS certificate reloads, a local UNIX control socket, built-in health and metrics endpoints, structured access logging, and systemd integration.

## Signals

Send signals to the single-process server or the cluster supervisor (recorded in `--pidfile PATH` when configured):

| Signal | Single process | Cluster supervisor (`--workers > 1`) |
|---|---|---|
| `SIGTERM`, `SIGINT` | Marks unhealthy, sends `GOAWAY`, waits `goaway_delay`, drains open requests up to `drain_timeout`, and exits | Drains all workers gracefully and exits |
| `SIGHUP` | Reloads TLS files from disk. Replacing a context with client authentication enabled before or after reload closes existing connections so clients must authenticate again. | Reloads TLS contexts across all workers |
| `SIGUSR1` | Not handled | Rolling restart: replaces workers one at a time, halting if a replacement fails to boot |
| `SIGUSR2` | Not handled | Launches a new supervisor inheriting all listening sockets and hands off once ready |
| `SIGTTIN`, `SIGINFO` | Prints backtraces of all live threads to stderr | Prints thread dumps across the supervisor and workers |

During a `SIGTERM` drain, configure active health checks on `--health-path` so your load balancer shifts traffic to another backend during `goaway_delay`. Allow time for the threaded server's 0.5-second first-byte wait and the TLS listener's 1-second handshake shutdown wait. See [Deployment policy](../policy/deployment.md) for recovery steps if a `SIGUSR1` rollout or `SIGUSR2` handoff fails.

## Ending streams during a drain

Long-lived handlers can finish early during a deployment or worker recycle. Check `response.draining?` or `stream.draining?` in a native handler, or call `env["tana.draining"].call` inside a Rack streaming body. Closing the listeners with `stop_accepting` alone leaves the signal false. It turns true at the start of `drain` or a direct `stop`.

The signal does not interrupt a blocked handler. Use timeouts on queue reads and other waits. A connected SSE client can receive a final retry interval before the handler returns. See the [SSE example](../reference/native_api.md#server-sent-events-tanasse).

## Control socket (`tana ctl`)

Passing `--control-unix PATH` opens a local UNIX control socket (mode `0600`) for inspecting and controlling the server without exposing management endpoints over TCP or tracking PIDs:

```sh
tana serve config.ru --workers 4 --control-unix /run/tana/control.sock
```

Send commands with `tana ctl`:

```sh
tana ctl --unix /run/tana/control.sock status
tana ctl --unix /run/tana/control.sock stats
tana ctl --unix /run/tana/control.sock restart
tana ctl --unix /run/tana/control.sock reload
tana ctl --unix /run/tana/control.sock threads
tana ctl --unix /run/tana/control.sock stop
```

Each command prints a single JSON line (`{"ok":true,...}`) and exits 0 on success or 1 on error. The control socket allows 1 second to write a reply; if a client stalls, Tana closes that connection and serves the next command. Restrict filesystem permissions on the control socket to operators.

## Health checks

Enable the built-in health endpoint with `--health-path /up` (or `config.health_path = "/up"`). Tana answers it directly on the reader thread with `200` while healthy, or `503` during shutdown or when a running app job has made no response progress for `config.stuck_after` seconds (default 60).

Use `tana health` to probe a running server from a script, container health check, or load balancer:

```sh
tana health --unix /run/tana/tana.sock --path /up --timeout 2
tana health --port 9292 --h1 --path /up
tana health --port 443 --h2 --tls-ca ca.pem --tls-sni app.example.com --path /up
```

`tana health` exits `0` on a complete `200` response and `1` otherwise. `--timeout` bounds the entire check, and the client reads at most 64 KiB including HTTP/2 framing or the HTTP/1.1 response head.

## Metrics

Tana always tracks request counts. Enabling the metrics endpoint also collects request duration and queue wait histograms. To collect histograms without serving metrics over HTTP, set `config.latency_histograms = true`. Access logs include timing fields independently of histogram collection.

For Internet-facing servers leave `metrics_path` unset and use `tana ctl --unix /run/tana/control.sock stats`. The control socket also accepts administrative commands. Restrict socket access to operators.

Enable the optional HTTP metrics endpoint with `--metrics-path /metrics` (or `config.metrics_path = "/metrics"`). It accepts `GET` and `HEAD` requests from local peers (loopback or UNIX) outside the configured `--trust-proxy` list. Requests from other peers or requests carrying `Forwarded` or `X-Forwarded-*` fall through to the application. Exclude the metrics path from public reverse-proxy routes.

By default, the endpoint responds in Prometheus text format (`text/plain; version=0.0.4`). Send `Accept: application/json` to receive JSON.

Key gauges, counters, and histograms include:

* Connections and requests: `tana_connections_active`, `tana_connections_total`, `tana_requests_active`, `tana_requests_total`, `tana_tunnels_active`, `tana_fibers_active`.
* Pool and buffer backpressure: `tana_pool_busy`, `tana_pool_queued`, `tana_pool_spares`, `tana_pool_rejected_total`, `tana_pool_expired_total`, `tana_body_buffered_bytes`, and event counters such as `limit.body_buffer` and `limit.rack_spool`.
* Latency histograms: `tana_request_duration_seconds` and `tana_request_queue_seconds` (buckets from `0.001` s to `10` s).

In cluster mode, each worker publishes metric snapshots roughly once per second. A scrape combines the responding worker's live counters with snapshots from the other workers (plus retired workers' cumulative totals and histograms). Compare `tana_cluster_workers_reporting` (or `workers_reporting` in JSON) against your configured worker count, and allow a second for snapshots to converge after traffic stops. A `SIGUSR2` supervisor handoff starts a new counter series.

## Access logs

Enable access logging with `--access-log` (or `config.access_log = true`). Tana writes log lines on a dedicated background thread (with a bounded 4,096-line queue so slow log destinations cannot block app threads).

* Format defaults to `logfmt`. Pass `--access-log-format json` (or set `config.access_log_format = :json`) for JSON lines.
* Query strings are omitted from access logs by default to avoid leaking tokens or PII. Pass `--access-log-query` (or `config.access_log_query = true`) to log query strings.
* In Ruby config, `config.access_log` also accepts a file path string, an `IO`, or any object responding to `#log(line)`.

## systemd integration

Tana implements the systemd notify protocol (`NOTIFY_SOCKET` and `WATCHDOG_USEC`), sending `READY=1` once listening, `WATCHDOG=1` while healthy and unstuck, and `STOPPING=1` when draining begins. In cluster mode the supervisor sends watchdog pings while at least one active worker has reported healthy within the watchdog period. Pass `--notify-file PATH` if you also want those readiness lines appended to a file.

Tana also supports systemd socket activation (`LISTEN_FDS` and `LISTEN_PID`), as well as explicit inherited descriptors via `--listen fd://N`. Install [tana.socket](../../examples/tana.socket) with [tana.service](../../examples/tana.service) and set `SocketGroup` to the proxy group. During a successful re-exec, the outgoing supervisor skips `STOPPING=1` so the replacement can continue serving.
