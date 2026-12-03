# Concurrency and tuning

Tana supports two execution models inside each worker process, a thread pool and a fiber reactor, and can run either model across multiple forked worker processes.

## Threaded mode and reactor mode

Threaded mode (`Tana::Server`, the default) handles requests across a fixed pool of `max_threads` worker threads (default 16). To keep CPU-heavy application handlers from starving connection reader threads on CRuby, `tana serve` sets `RUBY_THREAD_TIMESLICE=10` (configurable with `--timeslice`) and lowers application thread priority (`config.app_priority`, default `-3`). Threaded mode is safe for extensions or libraries that block outside Ruby's fiber scheduler.

Reactor mode (`Tana::Server::Reactor`, enabled with `--reactor` or `config.mode = :reactor`) runs a single-threaded CRuby Fiber scheduler with one fiber per connection and stream. It avoids thread context-switching overhead and scales cleanly for I/O-bound workloads (database queries, upstream API calls, and streaming responses) when your libraries yield to Ruby's `Fiber::Scheduler`.

In reactor mode, `config.selector` chooses the underlying I/O wait backend:

* `:auto` (default) uses the optional `io-event` gem when installed, and falls back to pure-Ruby `IO.select`.
* `:io_event` requires `io-event` explicitly.
* `:select` forces pure-Ruby `IO.select`.

```ruby
Tana.configure do |config|
  config.mode = :reactor
  config.selector = :auto
end
```

## Multi-process clusters

Passing `--workers COUNT` (or setting `config.workers` or `WEB_CONCURRENCY`) starts a supervisor process that forks `COUNT` worker processes sharing the listening sockets. The supervisor monitors workers, respawns crashed workers automatically, and coordinates `SIGUSR1` rolling restarts and `SIGUSR2` zero-downtime supervisor upgrades.

If you also pass `--preload` (or set `config.preload = true`), the supervisor loads the application before forking workers so copy-on-write memory is shared across processes. When preloading, use `before_fork` and `after_fork` hooks in `config/tana.rb` to close parent database or cache connections before forking and re-establish them inside each worker:

```ruby
Tana.configure do |config|
  config.workers = 4
  config.preload = true

  config.before_fork = lambda do
    ActiveRecord::Base.connection_pool.disconnect! if defined?(ActiveRecord::Base)
  end

  config.after_fork = lambda do |_worker_index|
    ActiveRecord::Base.establish_connection if defined?(ActiveRecord::Base)
  end
end
```

When `--reuse-port` is enabled on TCP listeners, sockets are bound with `SO_REUSEPORT` so the kernel distributes incoming connections across listeners.

## Worker recycling

Cluster mode supports automatic worker recycling to bound long-term memory growth:

* `--worker-max-requests COUNT` (or `config.worker_max_requests`) recycles each worker after serving roughly `COUNT` requests. To prevent all workers from restarting at the same time, Tana staggers slot `i` (zero-indexed) across `W` workers to `COUNT + floor(COUNT * i / (10 * W))`.
* `--worker-max-rss-mb MB` (or `config.worker_max_rss_mb`) recycles a worker once its RSS exceeds `MB` megabytes.

In both cases, the supervisor boots a replacement worker and waits for it to become ready before draining the old worker. If the replacement fails to boot, the old worker stays online. See [Deployment policy](../policy/deployment.md) for full capacity and recycling details.

## Tuning with `tana tune`

Because the fastest setup depends on your app's CPU work, database latency, and memory budget, Tana ships a built-in benchmark command that tests candidate thread-pool, reactor, and cluster configurations over a local UNIX socket:

```sh
tana tune config.ru --path /
```

You can test multiple endpoints, send custom headers, pass `--h1` to benchmark HTTP/1.1, constrain recommendations by latency or memory, and write the winning configuration directly to `config/tana.rb`:

```sh
tana tune config.ru \
  --path / \
  --path /items \
  --header "Accept: application/json" \
  --h1 \
  --concurrency 32 \
  --duration 5 \
  --runs 3 \
  --max-rss-mb 512 \
  --max-p99-ms 50 \
  --write config/tana.rb
```

See [CLI reference](../reference/cli.md) for all `tana tune` options.
