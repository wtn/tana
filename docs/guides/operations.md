# Operations

Tana supports zero-downtime restarts, live TLS certificate reloads, a local UNIX control socket, built-in health and metrics endpoints, background access logging, and systemd integration.

## Signals

Send signals to the single-process server or the cluster supervisor (written to `--pidfile PATH` when configured):

| Signal | Single process | Cluster supervisor (`--workers > 1`) |
|---|---|---|
| `SIGTERM`, `SIGINT` | Marks unhealthy, sends `GOAWAY`, waits `goaway_delay`, drains open requests up to `drain_timeout`, and exits. | Drains all workers gracefully and exits. |
| `SIGHUP` | Reloads TLS files from disk. If client certificate verification is enabled before or after reload, existing connections close so clients re-authenticate. | Reloads TLS contexts across all workers. |
| `SIGUSR1` | Not handled. | Rolling restart: replaces workers one at a time and halts if a replacement fails to boot. |
| `SIGUSR2` | Not handled. | Spawns a new supervisor inheriting all listening sockets and hands off once ready. |
| `SIGTTIN`, `SIGINFO` | Prints backtraces of live threads to stderr. | Prints thread backtraces across the supervisor and all workers. |

For zero-downtime `SIGTERM` drains behind a load balancer, configure active health checks on `--health-path` so traffic shifts away during `goaway_delay`. Leave extra margin for the threaded server's 0.5-second first-byte wait and the TLS listener's 1-second handshake shutdown wait. See [Deployment policy](../policy/deployment.md) for recovery steps if a `SIGUSR1` rollout or `SIGUSR2` handoff fails.

## Ending streams during a drain

Long-lived streaming handlers can exit cleanly during a deployment or worker recycle by checking `response.draining?` or `stream.draining?` in native applications, or calling `env["tana.draining"].call` inside a Rack streaming body. Closing listeners with `stop_accepting` alone leaves this flag `false`. It becomes `true` when `drain` or `stop` starts.

Because draining does not interrupt blocked threads or fibers, use bounded timeouts when waiting on queues or pubsub channels. Before returning, an SSE handler can send a `retry` hint so clients reconnect promptly (see the [SSE example](../reference/native_api.md#server-sent-events-tanasse)).

## Control socket (`tana ctl`)

Passing `--control-unix PATH` opens a local UNIX control socket (mode `0600`) for inspecting and managing the server without exposing TCP management ports or tracking PIDs:

```sh
tana serve config.ru --workers 4 --control-unix /run/tana/control.sock
```

Query or control the server with `tana ctl`:

```sh
tana ctl --unix /run/tana/control.sock status
tana ctl --unix /run/tana/control.sock stats
tana ctl --unix /run/tana/control.sock restart
tana ctl --unix /run/tana/control.sock reload
tana ctl --unix /run/tana/control.sock threads
tana ctl --unix /run/tana/control.sock stop
```

Each command prints one JSON line (`{"ok":true,...}`) and exits `0` on success or `1` on error. Tana bounds control replies to 1 second so a stalled client cannot block subsequent commands. Because the socket accepts administrative actions, restrict its filesystem access to operators.

## Health checks

Enable the built-in health endpoint with `--health-path /up` (`config.health_path = "/up"`). Tana answers directly on the reader thread with `200` while healthy, or `503` while shutting down or when a running request has made no response progress for `config.stuck_after` seconds (default 60).

Use `tana health` from scripts, container probes, or load balancers:

```sh
tana health --unix /run/tana/tana.sock --path /up --timeout 2
tana health --port 9292 --h1 --path /up
tana health --port 443 --h2 --tls-ca ca.pem --tls-sni app.example.com --path /up
```

`tana health` exits `0` on a complete `200` response and `1` otherwise. `--timeout` bounds the entire probe, and responses are capped at 64 KiB.

## Metrics

Tana always tracks request and error counters. Enabling the HTTP metrics endpoint also enables request duration and queue wait histograms. To record histograms without exposing an HTTP route, set `config.latency_histograms = true`. Access logs record request timings regardless of histogram settings.

On public deployments, prefer leaving `metrics_path` unset and reading metrics via `tana ctl --unix /run/tana/control.sock stats`. If you enable `--metrics-path /metrics` (`config.metrics_path = "/metrics"`), Tana serves `GET` and `HEAD` requests only from local peers (loopback or UNIX) outside `--trust-proxy`, and passes requests carrying `Forwarded` or `X-Forwarded-*` headers through to the application. Also exclude the metrics path from public reverse-proxy routes.

The endpoint defaults to Prometheus text format (`text/plain; version=0.0.4`) and returns JSON when `Accept: application/json` is sent:

* **Connections and requests:** `tana_connections_active`, `tana_connections_total`, `tana_requests_active`, `tana_requests_total`, `tana_tunnels_active`, and `tana_fibers_active`.
* **Pools and backpressure:** `tana_pool_busy`, `tana_pool_queued`, `tana_pool_spares`, `tana_pool_rejected_total`, `tana_pool_expired_total`, `tana_body_buffered_bytes`, and limit counters such as `limit.body_buffer` and `limit.rack_spool`.
* **Latency histograms:** `tana_request_duration_seconds` and `tana_request_queue_seconds` (buckets from `0.001` s to `10` s).

In cluster mode, workers publish snapshots roughly once per second. Scrapes combine the answering worker's live counters with peer snapshots and retired workers' cumulative totals. Check `tana_cluster_workers_reporting` (`workers_reporting` in JSON) against your configured worker count, and note that a `SIGUSR2` supervisor handoff resets cumulative counters.

## Access logs

Enable access logging with `--access-log` (`config.access_log = true`). Log lines are written on a background thread through a bounded 4,096-line queue so slow log sinks do not stall request handlers:

* **Format:** defaults to `logfmt`. Pass `--access-log-format json` (`config.access_log_format = :json`) for JSON lines.
* **Query strings:** omitted by default to avoid logging tokens or personal data. Pass `--access-log-query` (`config.access_log_query = true`) to include them.
* **Destinations:** in Ruby configuration, `config.access_log` also accepts a file path, an `IO` object, or any object responding to `#log(line)`.

## systemd integration

Tana supports the systemd notify protocol (`NOTIFY_SOCKET` and `WATCHDOG_USEC`), sending `READY=1` once listening, `WATCHDOG=1` while healthy and unstuck, and `STOPPING=1` when draining starts. In cluster mode, the supervisor sends watchdog pings as long as at least one active worker reported healthy within the watchdog window. Pass `--notify-file PATH` to mirror readiness lines to a file.

Tana also supports systemd socket activation (`LISTEN_FDS` and `LISTEN_PID`) and explicit inherited descriptors (`--listen fd://N`). Pair [tana.socket](../../examples/tana.socket) with [tana.service](../../examples/tana.service) and set `SocketGroup` to the reverse proxy's group. During a `SIGUSR2` re-exec, the outgoing supervisor omits `STOPPING=1` so systemd keeps the service active for the replacement supervisor.
