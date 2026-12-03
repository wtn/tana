# Deployment policy

This policy defines operational boundaries, caching rules, capacity budgets, restart semantics, and cluster metrics for production deployments.

## Proxy and file boundaries

| Rule | Behavior |
|---|---|
| `DEPLOY-PROXY` | `--trust-proxy` restricts which immediate peers may supply forwarding headers (`--proxy-header forwarded` or `x-forwarded-for`). Tana picks the rightmost address outside the trusted networks as the client IP. Forwarding scheme and host requires `--proxy-scheme` and `--proxy-host`. |
| `DEPLOY-HTTPS` | Behind TLS terminators, forward the client scheme so frameworks like Rails `force_ssl` do not redirect in a loop. Enable `assume_ssl` only when the edge guarantees HTTPS ([Rails production tests](rack.md#production)). |
| `DEPLOY-PUBLIC` | `--public DIR` serves regular files from `DIR` before calling the application. Keep private files outside `DIR`. Dot-prefixed path segments other than `.well-known` fall through to the application. |
| `DEPLOY-SENDFILE` | `--x-sendfile-root DIR` confines `X-Sendfile` responses to `DIR`; authorize access in the application before setting the header. Using `--x-sendfile` without a root allows serving any readable file on the host. |
| `DEPLOY-METRICS` | On public servers, leave `metrics_path` unset and query `tana ctl --unix /run/tana/control.sock stats`. When enabled, `--metrics-path` answers `GET` and `HEAD` only from local peers outside `--trust-proxy` without `Forwarded` or `X-Forwarded-*` headers, and warns at startup if `--trust-proxy` is unset. Exclude the metrics path from public proxy routes and restrict the control socket to operators. |

## Caching and compression

* `DEPLOY-ASSET` leaves `Cache-Control` lifetimes to the application or reverse proxy because `public_dir` can hold both fingerprinted assets and mutable files. Use long lifetimes only on fingerprinted URLs. Tana adds `ETag` validators and honors conditional revalidation.
* `DEPLOY-VARIANT` preserves `Vary: Accept-Encoding` and per-representation validators for shared caches. Byte ranges apply to the selected representation, multi-range requests fall back to the full file (`200`), and `Cache-Control: no-transform` disables `--compress`.

## Capacity

Size `body_timeout` for the largest supported upload at the slowest acceptable rate (the 300-second default fits 100 MiB at ~342 KiB/s). Buffering reverse proxies absorb uploads before forwarding to Tana, so configure proxy upload timeouts and temporary space separately.

Each worker bounds concurrent in-memory body buffers (`max_buffered_body_bytes_per_address`, default 128 MiB) and disk spools (`max_spooled_body_bytes_per_address`, default 128 MiB) across HTTP/1 and HTTP/2. IPv4-mapped IPv6 addresses map to IPv4, IPv6 peers share `/64` buckets, trusted proxies supply the client address, and unresolved UNIX peers share one bucket. Size per-address caps for shared NATs while keeping them below server-wide caps, and point `TMPDIR` at a private filesystem with sufficient space and file descriptors (unlinked spools hold disk blocks until closed).

`DEPLOY-BUDGET` applies per worker process. Across `W` workers each running one Rack adapter, default ceilings are `W * 256 MiB` for in-memory request bodies, `W * 256 MiB` for server disk spools above `body_buffer_limit`, and `W * 256 MiB` for Rack streaming spools of unknown-length uploads. Reserve extra memory, disk, and database pool headroom for worker overlap during rolling replacements.

Exhausting `max_buffered_body_bytes` resets the HTTP/2 stream or returns `503` on HTTP/1 (`limit.body_buffer`). Exhausting server or Rack disk spools returns `503` (`limit.body_spool` or `limit.rack_spool`). Track `pool_queued`, `pool_rejected_total`, and `pool_expired_total` for thread-pool saturation (see [resource limits](../reference/configuration.md#resource-limits)).

## Restart and recovery

* `DEPLOY-RECYCLE`: staggers `--worker-max-requests N` across `W` workers so slot `i` recycles at `N + floor(N * i / (10 * W))`. Replacement workers must report ready before old workers drain, and boot failures keep existing workers online.
* `DEPLOY-RESTART`: `SIGUSR1` replaces workers one by one and halts on boot failure. Because a halted rollout can leave old and new code serving concurrently, inspect worker PIDs and logs before retrying.
* `DEPLOY-REEXEC`: `SIGUSR2` spawns a new supervisor inheriting the listening sockets and keeps the old supervisor active if startup fails. Verify the PID file, control socket, and responses after handoff.
* `DEPLOY-DRAIN`: `SIGTERM` marks health checks `503`, sends `GOAWAY`, waits `goaway_delay`, and drains active streams up to `drain_timeout`. Ensure active load-balancer health checks shift traffic to a backup backend within `goaway_delay` (accounting for the 0.5-second threaded first-byte wait and 1-second TLS handshake shutdown wait, verified in `test/integration/test_live_proxies.rb`).

## Observing a cluster

`DEPLOY-SNAPSHOT` writes per-worker metric snapshots roughly once per second. Workers combine their own live counters with peer snapshots and retired workers' cumulative totals (and histograms when `metrics_path` or `latency_histograms` is enabled). Check `workers_reporting` against `config.workers`, allow 1 second for idle convergence, and treat `SIGUSR2` handoffs as counter resets.

## Unverified

* Production memory and disk ceilings vary by workload, and local proxy tests do not model multi-host load-balancer health-check propagation delays.
