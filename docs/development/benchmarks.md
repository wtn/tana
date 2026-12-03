# Benchmarks and profiling

Scripts under `bench/` measure HTTP/1 allocations, steady-state throughput, tail latency under CPU load, WebSocket masking, fuzzing coverage, and long-running cluster soak stability.

## Profiling HTTP/1 allocations

Run the allocation profiler on CRuby for either threaded or reactor mode:

```sh
ruby -Ilib bench/allocations.rb threaded
ruby -Ilib bench/allocations.rb reactor
```

The script warms up a persistent TCP connection and measures 500 requests to the `/small` endpoint from `bench/throughput_server.rb`, running the client in a separate process to keep client allocations out of the server heap. Output includes total allocations (including the benchmark app and server background work) plus every allocation site averaging at least 0.1 objects per request.

## Throughput benchmarks

`bench/throughput.rb` measures requests per second, latency percentiles, errors, CPU time, allocations, RSS, and physical footprint across Tana modes, Rails, Puma, Falcon, or a compiled Spinel binary:

```sh
ruby -Ilib bench/throughput.rb tana-http1 5 --tcp
ruby -Ilib bench/throughput.rb tana-reactor-rack 5 --workers 2 --runs 3
ruby -Ilib bench/throughput.rb tana-tls 5 --tls --json bench/baselines/local.json
```

Supported kinds include `tana`, `tana-rack`, `tana-http1`, `tana-http1-rack`, `tana-reactor`, `tana-reactor-rack`, `tana-reactor-h1`, `tana-reactor-h1-rack`, `rails-threaded`, `rails-reactor`, `puma`, `falcon`, or a path to a compiled Spinel binary. Appending `-tls` (or passing `--tls`) enables TLS 1.3 over loopback TCP and adds a dedicated handshake benchmark.

Useful flags (also configurable via `TANA_BENCH_*` environment variables):

* `--h2-mode multi|single|both` switches between multi-connection HTTP/2 and single-connection multiplexing (default `multi`).
* `--paths LIST` and `--concurrency LIST` select endpoints (default `/small,/2k,/100k,/sleep`) and concurrency levels (default `1,16,64`).
* `--workers N`, `--threads N`, and `--db-pool N` control cluster workers, app threads, and Active Record pool size.
* `--runs N` and `--warmup S` repeat each cell and report medians with coefficient of variation.
* `--json PATH`, `--baseline PATH`, and `--tolerance PCT` save structured baselines and exit `1` on throughput or CPU regressions (reference baselines live in `bench/baselines/`).

## Latency under CPU load

`bench/latency.rb` measures probe latency on `/fast` while concurrent connections hammer `/cpu` (default 5 ms of Ruby CPU work per request, configurable via `TANA_BENCH_CPU_MS`), optionally alongside idle connections (`TANA_BENCH_IDLE`):

```sh
ruby -Ilib bench/latency.rb 5
```

This script verifies how `RUBY_THREAD_TIMESLICE` and `Config#app_priority` keep reader threads responsive during CPU-heavy Ruby handlers.

## Live-operations soak test

Run `bundle exec rake soak` (or `ruby bench/soak.rb`) to launch a TLS cluster under mixed traffic (HTTP/2 and HTTP/1.1 requests, multipart uploads, WebSocket echoes, SSE streams, slow reads, cancellations, and disconnects) while triggering worker recycling (`--worker-max-requests`), `SIGUSR1` rolling restarts, live TLS certificate rotation (`tana ctl reload`), `SIGUSR2` supervisor handoffs, and pool saturation:

```sh
ruby bench/soak.rb --duration 120 --workers 2 --max-rss-growth 1.5
```

A background sampler tracks RSS, physical footprint, open file descriptors, temporary files, and cluster metrics. After a quiet drain period, the runner verifies zero leaks or errors and exits `1` if any check fails. Pass `--binary PATH` or `--cli PATH` to soak-test a Spinel-compiled server or CLI binary.

## Micro-benchmarks and fuzzing

* `bench/scans.rb`, `bench/engine.rb`, `bench/mask.rb`, `bench/hops.rb`, `bench/select.rb`, and `bench/cable_memory.rb` isolate scanner speed, HTTP/2 engine throughput, WebSocket masking, proxy hop overhead, selector behavior, and Action Cable memory per idle connection.
* `bench/fuzz.rb` runs coverage-guided fuzzing across the parsers in `test/support/fuzz_targets.rb` (HTTP/1 head, chunked decoder, HPACK, frames, HTTP/2 connection engine, and multipart).
