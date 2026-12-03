# Concurrency and tuning

Tana provides two execution models inside each worker process, a **thread pool** and a **fiber reactor**, and can run either model across multiple forked worker processes.

## Threaded mode and reactor mode

**Threaded mode** (`Tana::Server`, the default) runs requests across a pool of up to `max_threads` worker threads (default 16). To prevent CPU-heavy application handlers from starving connection reader threads on CRuby, `tana serve` sets `RUBY_THREAD_TIMESLICE=10` (configurable via `--timeslice`) and lowers application thread priority (`config.app_priority`, default `-3`). Use threaded mode when application code or native extensions block outside Ruby's fiber scheduler.

**Reactor mode** (`Tana::Server::Reactor`, enabled with `--reactor` or `config.mode = :reactor`) runs a single-threaded CRuby `Fiber::Scheduler` with one fiber per connection and stream. Because fibers avoid thread context-switching overhead, reactor mode scales well for I/O-bound workloads such as database queries, upstream HTTP calls, and streaming responses, provided those libraries yield to the fiber scheduler.

In reactor mode, `config.selector` selects the I/O backend:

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

Passing `--workers COUNT` (or setting `config.workers` or `WEB_CONCURRENCY`) starts a supervisor process that forks `COUNT` workers sharing the listening sockets. The supervisor respawns crashed workers automatically and coordinates `SIGUSR1` rolling restarts and `SIGUSR2` zero-downtime supervisor upgrades.

Adding `--preload` (or `config.preload = true`) loads the application in the supervisor before forking so workers share copy-on-write memory. When preloading, configure `before_fork` and `after_fork` hooks in `config/tana.rb` to close parent connections before forking and reconnect inside each worker:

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

Passing `--reuse-port` binds TCP listeners with `SO_REUSEPORT` so the kernel distributes incoming connections across sockets.

## Worker recycling

Cluster mode can recycle workers automatically to bound long-term memory growth:

* `--worker-max-requests COUNT` (`config.worker_max_requests`) recycles each worker after roughly `COUNT` requests. To avoid restarting every worker at once, Tana staggers slot `i` (zero-indexed) across `W` workers to `COUNT + floor(COUNT * i / (10 * W))`.
* `--worker-max-rss-mb MB` (`config.worker_max_rss_mb`) recycles a worker once its RSS exceeds `MB` megabytes.

For both triggers, the supervisor waits for a replacement worker to become ready before draining the old worker. If the replacement fails to boot, the existing worker remains online. See [Deployment policy](../policy/deployment.md) for capacity and rollout details.

## Tuning with `tana tune`

Optimal concurrency settings depend on an application's CPU work, I/O latency, and memory budget. To find the best fit empirically, `tana tune` benchmarks candidate thread-pool, reactor, and cluster setups over a local UNIX socket:

```sh
tana tune config.ru --path /
```

You can test multiple endpoints, add request headers, benchmark HTTP/1.1 with `--h1`, enforce memory or tail-latency caps, and write the winning configuration to `config/tana.rb`:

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

See [CLI reference](../reference/cli.md) for all `tana tune` flags.
