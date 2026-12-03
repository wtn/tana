# Deployment policy

This document covers operational boundaries, caching, capacity budgeting, restarts, and cluster observability for deploying Tana.

## Proxy and file boundaries

| Rule | Behavior |
|---|---|
| `DEPLOY-PROXY` | `--trust-proxy` specifies which immediate peers are allowed to supply forwarding headers. `--proxy-header forwarded` reads `Forwarded`, while `--proxy-header x-forwarded-for` reads the `X-Forwarded-*` headers. The rightmost address outside the trusted networks is treated as the client. Accepting forwarded schemes and hosts requires `--proxy-scheme` and `--proxy-host`, respectively. |
| `DEPLOY-HTTPS` | Configure the TLS terminator to send the forwarded scheme. Under Rails `force_ssl`, a missing HTTPS scheme can cause an infinite redirect loop to the same URL. Use `assume_ssl` only when the deployment guarantees HTTPS at the edge (see [Rails production tests](rack.md#production)). |
| `DEPLOY-PUBLIC` | `--public DIR` allows direct static file delivery from `DIR` before routing to the application. Keep private files outside `DIR`. Any path segment starting with `.` other than `.well-known` falls through to the application. |
| `DEPLOY-SENDFILE` | `--x-sendfile-root DIR` enables serving files chosen by the application while restricting resolved paths to `DIR`. Applications should perform authorization checks before setting the header. Using `--x-sendfile` without a root allows the application to serve any readable file on the filesystem. |
| `DEPLOY-METRICS` | For public deployments leave `metrics_path` unset and run `tana ctl --unix /run/tana/control.sock stats`. The optional HTTP endpoint accepts `GET` and `HEAD` from local peers outside the trusted proxy list and refuses requests carrying `Forwarded` or `X-Forwarded-*` headers. `tana serve` warns at startup if `metrics_path` is enabled without `--trust-proxy`. A local proxy can omit forwarding headers. Exclude the metrics path from public routes and restrict the control socket to operators. |

## Caching and compression

`DEPLOY-ASSET` leaves cache lifetimes to the application or reverse proxy, because Tana's public directory may hold both fingerprinted assets and mutable files. Apply long cache lifetimes only to fingerprinted assets whose contents never change at a given URL. The Rails production integration test verifies asset paths against the Propshaft manifest and checks revalidation through nginx; the generated Rails app supplies `Last-Modified`, and Tana supplies an `ETag`.

`DEPLOY-VARIANT` keeps content negotiation visible to shared caches. Responses preserve `Vary: Accept-Encoding` along with the validator of the selected representation, and byte ranges apply to that selected representation. Requests asking for multiple byte ranges receive the full representation. When `--compress` is enabled, responses carrying `Cache-Control: no-transform` opt out of dynamic compression.

## Capacity

Set `body_timeout` to accommodate the largest expected upload at the slowest supported transfer rate. The default 300 seconds allows a 100 MiB upload at roughly 342 KiB/s with little time to spare. The deadline limits how long an incomplete request holds a reservation. Concurrent requests share a process budget and a per-address allowance. A buffering proxy receives the client upload first, so configure the proxy's own upload limits separately.

Each worker limits concurrent body buffers and disk spools separately across connections and HTTP versions. Both `max_buffered_body_bytes_per_address` and `max_spooled_body_bytes_per_address` default to 128 MiB. IPv4-mapped addresses count against the corresponding IPv4 address. IPv6 clients share an allowance within each `/64`. The server uses the client address from a trusted proxy and otherwise uses the socket peer. UNIX connections without a resolved address share one allowance.

Size the per-address allowance for clients behind a common NAT. Keep each allowance below the corresponding server limit to leave capacity for other clients. Allow space for HTTP/2 chunk overhead in memory and the largest upload the server should spool on disk. Setting the per-address limit to zero keeps the process limit in effect.

Use a private writable `TMPDIR` on a filesystem with enough space for concurrent uploads. Monitor free space and open descriptors alongside `body_spooled_bytes`. Unlinked files consume disk space until the file closes. Budget separately for the proxy's temporary files. Set process memory and file descriptor limits using peak measurements during uploads and worker replacement.

`DEPLOY-BUDGET` enforces limits per process. With `W` workers each running one Rack adapter, the combined default in-memory body buffer allowance across HTTP/1 and HTTP/2 is `W * 256 MiB` (HTTP/2 includes per-chunk overhead), the server disk spool allowance for bodies past `body_buffer_limit` is `W * 256 MiB`, and the Rack adapter spool allowance (used for unknown-length bodies in streaming mode) is `W * 256 MiB`. These ceilings govern separate resources and do not predict total RSS. Count any additional adapters separately, reserve extra headroom while a replacement worker overlaps a draining worker, and size database connection pools for the sum of all active worker pools.

When the body buffer limit is hit, Tana cancels the HTTP/2 stream (or returns 503 on HTTP/1) and increments `limit.body_buffer`. When the server spool limit is hit, Tana returns 503 and increments `limit.body_spool`. When the Rack spool limit is hit, Tana returns 503 and increments `limit.rack_spool`. Operators can monitor `pool_queued`, `pool_rejected_total`, and `pool_expired_total` to distinguish queued requests, immediate refusals, and expired waits (see [resource limits](../reference/configuration.md#resource-limits)).

## Restart and recovery

* `DEPLOY-RECYCLE` staggers a per-worker request limit `N` across `W` slots so workers do not recycle simultaneously: slot `i` (zero-indexed) receives `N + floor(N * i / (10 * W))`. A replacement worker boots before the old worker drains; if the replacement fails to boot, the old worker stays online.
* `DEPLOY-RESTART` handles `SIGUSR1` by replacing workers one at a time. A boot failure halts the rollout, so check worker PIDs, readiness, and application logs before retrying, since a partial restart can leave two code versions running side by side.
* `DEPLOY-REEXEC` handles `SIGUSR2` by launching a new supervisor that inherits the listening sockets. If the new supervisor fails to become ready, the old supervisor remains active. After a successful handoff, verify the PID file, control socket, and served responses.
* `DEPLOY-DRAIN` expects a healthy backup backend during `SIGTERM`, with active health checks configured on the health path. The threaded server marks itself unhealthy, sends `GOAWAY`, waits `goaway_delay`, and lets in-flight requests complete up to `drain_timeout`. Account for the threaded server's 0.5-second first-byte wait and the TLS listener's 1-second handshake shutdown wait. The [proxy tests](../../test/integration/test_live_proxies.rb) verify HAProxy failover and SSE streams across an nginx reload.

## Observing a cluster

`DEPLOY-SNAPSHOT` publishes worker metric snapshots roughly once per second. Each worker answers a scrape by combining its own live counters with snapshots from the other workers, while the supervisor aggregates snapshots across the whole cluster. As a result, consecutive scrapes can differ slightly while a snapshot is in flight. Check `workers_reporting` against the configured worker count and allow a moment for readings to settle after traffic stops.

Setting `metrics_path` or enabling `latency_histograms` collects bucket counts and sums for request duration and queue wait. Retired workers keep contributing to cumulative counters and histograms while their live gauges drop away. A `SIGUSR2` handoff starts a fresh series of totals and should be treated as a counter reset.

## Unverified

* Appropriate memory and disk ceilings depend on each application's concurrency, workload, and environment limits.
* Local integration tests do not measure load-balancer propagation delays across separate hosts.
