# Action Cable adapter policy

This document covers the design choices of `lib/tana/action_cable.rb`, which runs Action Cable over `Tana::WebSocket::Connection`. It is based on the internals of Action Cable 8.1 (`connection/base.rb`, `connection/web_socket.rb`, `connection/client_socket.rb`, `connection/stream.rb`, `server/base.rb`, and `channel/streams.rb`). Because Rails does not compile with Spinel, this adapter lives outside the Spinel build.

## Loading

Using the adapter requires a single initializer in the Rails application:

```ruby
# config/initializers/tana.rb
require "tana/action_cable"
```

There is no Railtie and no automatic loading. Requiring the file prepends `Tana::ActionCable::Connection` onto `ActionCable::Connection::Base` via `ActiveSupport.on_load(:action_cable_connection)`. The application is then served with `tana serve config.ru`, mounting `ActionCable.server` as usual.

## What is replaced

Normally, Action Cable takes over the client socket using `rack.hijack` and frames WebSocket traffic with `websocket-driver` on its `nio4r` event loop (`ActionCable::Connection::WebSocket`, `ClientSocket`, and `Stream`). Because Tana represents WebSockets as extended `CONNECT` requests (which `websocket-driver` does not accept), Tana replaces the socket wrapper instead.

`ActionCable::Connection::Base` communicates with its socket object through six methods: `possible?`, `alive?`, `transmit`, `close`, `protocol`, and `rack_response`. `Tana::ActionCable::Socket` implements these six methods over `Tana::WebSocket::Connection`. The prepended `initialize` method calls `super` and replaces `@websocket` with a `Tana::ActionCable::Socket` whenever `env` includes `tana.websocket`. Requests arriving through any other server keep Action Cable's default socket.

Everything else in Action Cable remains untouched: `ActionCable::Server::Base#call`, the worker pool, pubsub adapters, subscriptions, channels, `Origin` verification (`allow_request_origin?` reads `HTTP_ORIGIN`), cookies, and sessions. `websocket-driver` and `nio4r` remain loaded by Action Cable, and Action Cable's event loop still runs its heartbeat timer.

Because those six methods and `@websocket` are private Action Cable internals, `Tana::ActionCable.check!` runs at load time and raises a `LoadError` (including the Action Cable version in the message) if `ActionCable::Connection::WebSocket` is missing any of the six methods or if `ActionCable::Connection::Base` lacks a private `websocket` reader.

## Rails versions

The adapter targets Rails 7.2 through 8.1. It is tested on Rails 8.0 and Rails 8.1 (`test/integration/test_action_cable.rb`; setting `TANA_TEST_RAILS` selects an installed version and verifies it in the generated app's lockfile). Rails 7.2 has not been tested locally.

## Connection lifecycle

1. `Tana::Rack::Adapter` inserts a `Tana::Rack::Acceptor` into `env["tana.websocket"]` only for extended `CONNECT` requests with `:protocol` set to `websocket` (`docs/policy/rack.md`).
2. `rack_response` calls `accept` on the acceptor, which sends 200 via `Tana::Response#accept_websocket`, and returns a streaming Rack body. The Rack adapter ignores the status and headers of that returned Rack response.
3. The adapter invokes the streaming body on the tunnel thread. The body fires `on_open`, calls `on_message` for each message returned by `read`, calls `on_error` if an error occurs, and finishes with `on_close` carrying the close reason and code (defaulting to 1006 if none was received). Action Cable dispatches channel work onto its worker pool just as it does with its built-in socket.
4. `transmit` is called from Action Cable's threads (workers for broadcasts and replies, or the event loop for pings) and delegates to `enqueue`.
5. `close` (triggered by an unauthorized connection, remote disconnect, or restart) sends a Close frame via `Tana::WebSocket::Connection#shutdown`, and the tunnel thread finishes once the client's Close frame arrives or `close_timeout` expires.

Subprotocol negotiation selects the first protocol offered by the client that appears in `ActionCable::INTERNAL[:protocols]` (`actioncable-v1-json` or `actioncable-unsupported`).

For keepalive, Tana sends a WebSocket Ping after `tunnel_idle_timeout` seconds without incoming bytes from the client. Action Cable's own 3-second ping messages are server-to-client traffic and do not reset Tana's idle timer; waking the tunnel thread to flush queued outbound bytes does not reset the timer either.

The adapter does not negotiate `permessage-deflate`.

## `transmit` does not block on the client

Action Cable's built-in socket buffers writes on its event loop so broadcasts return immediately. Because `Tana::WebSocket::Connection#write` waits for HTTP/2 send window, calling it directly from an Action Cable worker would allow a single stalled client to tie up a worker thread. Therefore, `transmit` calls `Tana::WebSocket::Connection#enqueue`, which returns immediately (`docs/policy/websocket.md`). Any bytes that cannot fit in the send window are queued for that connection and flushed by its tunnel thread.

If a client falls behind by more than the pending-byte limit, Tana closes it as a slow consumer with close code 1008, error `WEBSOCKET-SLOW-CONSUMER`, and increments the server's `tunnel.slow` counter by 1. The limit comes from `Config#tunnel_max_pending_bytes` (default 1,048,576, provisional), or `Tana::ActionCable.max_pending_bytes` if set by the application. Action Cable's JavaScript client automatically reconnects after a close.

Bytes buffered inside proxies or OS socket buffers are outside this limit. A burst can exceed the limit while a client is reading if the workers publish faster than the proxy drains the connection. When a new frame pushes a queue over the limit, Tana tries to send the pending bytes without waiting before deciding whether to close.

`test_slow_consumer` sends 200 broadcasts of 50,000 payload bytes in one burst through HAProxy and nginx with a 200,000-byte limit. The reading client receives the full stream and a follow-up message. The stalled client receives part of the stream before the connection closes.

Messages go onto the wire in the order Action Cable's workers invoke `transmit`. Because Action Cable's default worker pool has 4 threads, concurrent broadcasts can still arrive out of order, just as they can with Action Cable's native socket.

## Threads and memory

Each Action Cable connection uses one dedicated tunnel thread for its lifetime. `Config#max_tunnels` (default 1024, provisional; configurable via `Tana.config.max_tunnels`) caps concurrent connections per process, returning 503 above the limit. Unlike Action Cable's native event loop, which handles thousands of connections across a handful of threads, this adapter is intended for a smaller number of connections per process.

Behind HAProxy, an idle Action Cable connection uses roughly 340 KB and 3 threads with `http-reuse safe`, or roughly 111 KB and 1 thread with `http-reuse always` (see `examples/haproxy.cfg`).

## Unverified

* Rails 7.2 has not been tested.
* Only Chrome has been tested among browsers. `test_javascript_client_in_chrome` runs the gem's `actioncable.js` in headless Chrome through HAProxy (testing subscribe, perform, broadcast, and disconnect), while the remaining integration tests use a Ruby HTTP/1.1 client through HAProxy (covering welcome, subscribe, perform, broadcast, unsubscribe, pings, unauthorized connections, rejected origins, and slow consumers). Reconnection of the JavaScript client after a slow-consumer close is not currently tested.
* Pubsub adapters other than `async` (Redis, PostgreSQL, Solid Cable) have not been tested.
* Server restarts with active connections (`ActionCable.server.restart`) have not been tested.
* Binary messages (`transmit` called with a byte `Array`) have not been tested.
