# Action Cable adapter policy

`lib/tana/action_cable.rb` runs Action Cable over `Tana::WebSocket::Connection`, targeting the internals of Action Cable 7.2 through 8.1 (`connection/base.rb`, `connection/web_socket.rb`, `connection/client_socket.rb`, and `connection/stream.rb`) and Action Cable 8.2 (`server/socket.rb`, `server/socket/web_socket.rb`, `server/socket/client_socket.rb`, and `server/socket/stream.rb`), alongside `server/base.rb` and `channel/streams.rb`. Because Rails does not compile with Spinel, this adapter stays outside Spinel builds.

## Loading

Enable the adapter with a one-line Rails initializer:

```ruby
# config/initializers/tana.rb
require "tana/action_cable"
```

Tana provides no Railtie or auto-loading. When `ActionCable::Server::Socket` is defined (Rails 8.2), requiring the file checks Action Cable's socket interface immediately and prepends `Tana::ActionCable::Connection` onto `ActionCable::Server::Socket` directly—outside `ActiveSupport.on_load(:action_cable_connection)`, which on non-eager-loaded boots would otherwise run inside the first `Server::Socket#initialize` after `@websocket` is already built. On Rails 7.2 through 8.1, requiring the file hooks `ActiveSupport.on_load(:action_cable_connection)` to check the interface and prepend `Tana::ActionCable::Connection` onto `ActionCable::Connection::Base`. After loading, `tana serve config.ru` and `rails server -u tana` serve mounted `ActionCable.server` endpoints unchanged.

## What is replaced

By default, Action Cable hijacks the client socket via `rack.hijack` and frames WebSockets with `websocket-driver` on a `nio4r` loop. Because Tana represents WebSockets as HTTP/2-style extended `CONNECT` tunnels (which `websocket-driver` rejects), Tana replaces Action Cable's internal `@websocket` wrapper instead.

`ActionCable::Server::Socket` (Rails 8.2) or `ActionCable::Connection::Base` (Rails 7.2 through 8.1) calls six methods on `@websocket`: `possible?`, `alive?`, `transmit`, `close`, `protocol`, and `rack_response`. `Tana::ActionCable::Socket` implements those six methods atop `Tana::WebSocket::Connection` whenever `env` contains `tana.websocket`, leaving non-Tana servers on Action Cable's default socket.

All other Action Cable components stay intact: `ActionCable::Server::Base#call`, the worker pool, pubsub adapters, subscriptions, channels, `Origin` checks (`HTTP_ORIGIN`), cookies, sessions, and heartbeat timers. Because those six methods and `@websocket` are private Action Cable internals, `Tana::ActionCable.check!` verifies the version's WebSocket wrapper class (`ActionCable::Server::Socket::WebSocket` or `ActionCable::Connection::WebSocket`) and the private `websocket` reader on the prepended class, raising a `LoadError` naming the Action Cable version if the wrapper class or any signature is missing.

## Rails versions

The adapter targets Rails 7.2 through 8.2 and is tested against Rails 8.0, 8.1, and 8.2 (`test/integration/test_action_cable.rb`, selectable via `TANA_TEST_RAILS` for an installed gem version or `TANA_TEST_RAILS_PATH` for a Rails checkout).

## Connection lifecycle

1. `Tana::Rack::Adapter` populates `env["tana.websocket"]` with a `Tana::Rack::Acceptor` on extended `CONNECT` requests carrying `:protocol` `websocket` (`docs/policy/rack.md`).
2. `rack_response` calls `accept` on the acceptor (sending `200` via `Tana::Response#accept_websocket`) and returns a streaming Rack body whose status and headers the Rack adapter ignores.
3. Running on the tunnel thread, the streaming body fires `on_open`, dispatches each `read` message to `on_message`, reports failures to `on_error`, and finishes with `on_close` (defaulting to close code `1006`). Channel work runs on Action Cable's worker pool as usual.
4. `transmit` runs on Action Cable worker or event-loop threads and delegates to non-blocking `enqueue`.
5. `close` calls `Tana::WebSocket::Connection#shutdown` to send a Close frame, and the tunnel thread exits once the peer's Close frame arrives or `close_timeout` expires.

Subprotocol negotiation picks the first client-offered protocol present in `ActionCable::INTERNAL[:protocols]` (`actioncable-v1-json` or `actioncable-unsupported`). Tana sends a WebSocket Ping after `tunnel_idle_timeout` seconds without incoming client bytes. Outbound Action Cable 3-second heartbeat messages and outbox flushes do not reset this idle timer. The adapter does not negotiate `permessage-deflate`.

## Non-blocking `transmit` and slow consumers

Because `Tana::WebSocket::Connection#write` blocks when the HTTP/2 send window fills, calling it from `transmit` would let one stalled client block an Action Cable worker thread. Instead, `transmit` calls `enqueue`, queuing unsent bytes for the connection's tunnel thread (`docs/policy/websocket.md`).

When a client's queued bytes exceed `Config#tunnel_max_pending_bytes` (default 1 MiB, provisional) or `Tana::ActionCable.max_pending_bytes`, Tana tries a non-blocking flush first. If the queue remains over budget, Tana closes the client with code `1008` (`WEBSOCKET-SLOW-CONSUMER`) and increments `tunnel.slow`. Bytes buffered inside proxies or OS sockets do not count toward this cap. Action Cable's browser client reconnects automatically after closure.

`test_slow_consumer` bursts 200 broadcasts of 50,000 bytes through HAProxy and nginx under a 200,000-byte cap, verifying that an active reader receives the full stream while a stalled reader is closed. Frames enter the outbox in `transmit` call order, though concurrent Action Cable workers (default 4 threads) can still interleave broadcasts just as with Action Cable's built-in socket.

## Threads and memory

Each connection uses one tunnel thread up to `Config#max_tunnels` (default 1,024 per process, returning `503` above the cap). Behind HAProxy on macOS, an idle connection uses roughly 340 KB and 3 threads under `http-reuse safe`, or 111 KB and 1 thread under `http-reuse always` (`examples/haproxy.cfg`).

## Unverified

* Rails 7.2 has not been tested locally.
* Only Chrome (`test_javascript_client_in_chrome` running `actioncable.js` via HAProxy) and a Ruby HTTP/1.1 client have been tested. Automatic JS reconnection after a slow-consumer close is untested.
* Pubsub adapters outside `async` (Redis, PostgreSQL, and Solid Cable) have not been tested.
* `ActionCable.server.restart` with live connections and binary `transmit` payloads (byte `Array`) have not been tested.
