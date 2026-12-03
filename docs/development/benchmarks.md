# Benchmarks and profiling

Scripts under `bench/` measure per-request allocations, steady-state throughput, tail latency under CPU contention, parser micro-benchmarks, fuzzing coverage, and long-running cluster soak stability.

## Profiling HTTP/1 allocations

Measure CRuby per-request object allocations in threaded or reactor mode:

```sh
ruby -Ilib bench/allocations.rb threaded
ruby -Ilib bench/allocations.rb reactor
```

The profiler warms up a persistent TCP connection and measures 500 requests to `/small` on `bench/throughput_server.rb`. Because the client runs in a separate process, client allocations do not pollute the server heap. Output lists total allocations alongside every call site averaging at least 0.1 objects per request.

## Throughput benchmarks

`bench/throughput.rb` measures requests per second, latency percentiles, errors, CPU usage, allocations, RSS, and physical memory footprint across Tana modes, Rails, Puma, Falcon, or a compiled Spinel binary:

```sh
ruby -Ilib bench/throughput.rb tana-http1 5 --tcp
ruby -Ilib bench/throughput.rb tana-reactor-rack 5 --workers 2 --runs 3
ruby -Ilib bench/throughput.rb tana-tls 5 --tls --json bench/baselines/local.json
```

Target names include `tana`, `tana-rack`, `tana-http1`, `tana-http1-rack`, `tana-reactor`, `tana-reactor-rack`, `tana-reactor-h1`, `tana-reactor-h1-rack`, `rails-threaded`, `rails-reactor`, `puma`, `falcon`, or a path to a Spinel binary. Appending `-tls` or passing `--tls` runs TLS 1.3 over loopback TCP and includes a handshake benchmark.

Key options (also configurable via `TANA_BENCH_*` environment variables):

* `--h2-mode multi|single|both`: select multi-connection HTTP/2, single-connection multiplexing, or both (default `multi`).
* `--paths LIST` and `--concurrency LIST`: choose endpoints (default `/small,/2k,/100k,/sleep`) and concurrency levels (default `1,16,64`).
* `--workers N`, `--threads N`, and `--db-pool N`: set cluster worker count, thread count, and Active Record pool size.
* `--runs N` and `--warmup S`: repeat cells and report medians with coefficient of variation.
* `--json PATH`, `--baseline PATH`, and `--tolerance PCT`: write JSON results or compare against `bench/baselines/` and exit `1` on throughput or CPU regressions.

## Latency under CPU load

`bench/latency.rb` measures `/fast` probe latency while concurrent clients saturate `/cpu` (default 5 ms of Ruby CPU work per request via `TANA_BENCH_CPU_MS`), optionally alongside idle connections (`TANA_BENCH_IDLE`):

```sh
ruby -Ilib bench/latency.rb 5
```

Use this benchmark to verify that `RUBY_THREAD_TIMESLICE` and `Config#app_priority` keep reader threads responsive during CPU-bound handlers.

## Live-operations soak test

Run `bundle exec rake soak` (or `ruby bench/soak.rb`) to stress a TLS cluster with mixed HTTP/2, HTTP/1.1, multipart upload, WebSocket, SSE, slow-reader, and disconnect traffic. During the run, the harness triggers worker recycling, `SIGUSR1` rolling restarts, live TLS certificate reloads (`tana ctl reload`), `SIGUSR2` supervisor handoffs, and thread-pool saturation:

```sh
ruby bench/soak.rb --duration 120 --workers 2 --max-rss-growth 1.5
```

A background sampler tracks RSS, physical footprint, file descriptors, temporary files, and cluster metrics, then verifies a clean drain with zero leaks or errors. Pass `--binary PATH` or `--cli PATH` to soak-test Spinel-compiled binaries.

## Micro-benchmarks and fuzzing

* `bench/scans.rb`, `bench/engine.rb`, `bench/mask.rb`, `bench/hops.rb`, `bench/select.rb`, and `bench/cable_memory.rb` benchmark byte scanners, the HTTP/2 engine, WebSocket masking, proxy hops, I/O selectors, and idle Action Cable memory.
* `bench/fuzz.rb` runs coverage-guided fuzzing across all targets in `test/support/fuzz_targets.rb` (HTTP/1 head, chunked bodies, HPACK, HTTP/2 frames, HTTP/2 connection state, and multipart forms).
