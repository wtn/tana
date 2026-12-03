# Action Cable adapter policy

The choices of `lib/tana/action_cable.rb`, which runs Action Cable over `Tana::WebSocket::Connection`. Read in the source of Action Cable 8.1.4.1 on 2026-12-03 (`connection/base.rb`, `connection/web_socket.rb`, `connection/client_socket.rb`, `connection/stream.rb`, `server/base.rb`, `channel/streams.rb`). The adapter is outside the Spinel build: Rails does not compile with Spinel.

## Loading

The app has one step, an initializer:

```ruby
# config/initializers/tana.rb
require "tana/action_cable"
```

There is no Railtie and no automatic loading. The file prepends `Tana::ActionCable::Connection` to `ActionCable::Connection::Base` through `ActiveSupport.on_load(:action_cable_connection)`. The app is served with `tana serve config.ru` and mounts `ActionCable.server` as usual.

## What is replaced

Action Cable takes the socket of a client with `rack.hijack` and frames it with the websocket-driver gem on its nio4r event loop (`ActionCable::Connection::WebSocket`, `ClientSocket`, `Stream`). Tana has no `rack.hijack`, and the request is an extended CONNECT, which websocket-driver does not take for a WebSocket request.

`ActionCable::Connection::Base` talks to its socket object through six methods: `possible?`, `alive?`, `transmit`, `close`, `protocol` and `rack_response`. `Tana::ActionCable::Socket` has the six methods over a `Tana::WebSocket::Connection`. The prepended `initialize` calls `super` and then sets `@websocket` to a `Tana::ActionCable::Socket` when the env has the key `tana.websocket`. A request that came through another server keeps the socket of Action Cable.

Not replaced or patched: `ActionCable::Server::Base#call`, the worker pool, the pubsub adapters, subscriptions, channels, the check of the `Origin` field (`allow_request_origin?` reads `HTTP_ORIGIN`), cookies and the session. websocket-driver and nio4r stay loaded by Action Cable; the event loop still runs the timer of the heartbeat.

The six methods and the `@websocket` instance variable are private API of Action Cable. At load, `Tana::ActionCable.check!` raises a `LoadError` that names the Action Cable version when `ActionCable::Connection::WebSocket` lacks one of the six methods or `ActionCable::Connection::Base` has no private `websocket` reader.

## Rails versions

Written for Rails 7.2 to 8.1. Tested on Rails 8.1.4.1 and on Rails 8.0.5.2 (`test/integration/test_action_cable.rb`; `TANA_TEST_RAILS=8.0.5.2` selects an installed version, and the test asserts the Action Cable version in the lock file of the generated app). Rails 7.2 is untested: it is not installed here.

## The path of a connection

1. `Tana::Rack::Adapter` puts a `Tana::Rack::Acceptor` in the env under `tana.websocket` for an extended CONNECT request with `:protocol` `websocket`, and for no other request (`policy/rack.md`).
2. `rack_response` calls `accept` on the acceptor, which sends the 200 through `Tana::Response#accept_websocket`, and returns a response with a streaming body. The adapter does not send the status and the headers of that response.
3. The adapter calls the body on the thread of the tunnel. The body calls `on_open`, then `on_message` for each message that `read` returns, then `on_error` when the connection has an error and `on_close` with the close reason and the close code (1006 with none). Action Cable runs the channel code on its worker pool, as with its own socket.
4. `transmit` is called from the threads of Action Cable (a worker for a broadcast or a reply, the event loop for the ping) and calls `enqueue`.
5. `close` from Action Cable (an unauthorized connection, a remote disconnect, a restart) sends the Close frame through `Tana::WebSocket::Connection#shutdown`, and the thread of the tunnel ends the connection when the Close frame of the client arrives or `close_timeout` passes.

Subprotocol: the first protocol in the offer of the client that is in `ActionCable::INTERNAL[:protocols]` (`actioncable-v1-json`, `actioncable-unsupported`).

Keepalive: the Ping of Tana after `tunnel_idle_timeout` seconds with no bytes from the client. Action Cable also sends its ping message every 3 seconds, which is traffic from the server and does not restart the idle wait of Tana; a wake of the tunnel thread for held bytes does not restart the wait either.

permessage-deflate is not negotiated by the adapter.

## transmit does not wait for the client

The socket of Action Cable buffers writes on its event loop, so a broadcast returns at once. `Tana::WebSocket::Connection#write` waits for send window, and a broadcast runs on a worker of Action Cable, so one client that stops reading would hold the worker. `transmit` therefore calls `Tana::WebSocket::Connection#enqueue`, which does not wait (`policy/websocket.md`): the bytes that the send window does not take are held for that connection, and the thread of the tunnel sends them.

A client that falls more than the bound behind is closed as a slow consumer: close code 1008, `error` `WEBSOCKET-SLOW-CONSUMER`, and 1 added to the counter `tunnel.slow` of the server. The bound is `Config#tunnel_max_pending_bytes` of the server (1048576, provisional), or `Tana::ActionCable.max_pending_bytes` when the app sets it. The JavaScript client of Action Cable reconnects after a close.

Bytes that the proxy and the sockets hold are outside the bound: in `test_slow_consumer`, with a bound of 200000 bytes and 10 MB of broadcasts through HAProxy, the slow client had received part of the broadcasts when its connection ended.

The order of broadcasts on the wire is the order in which the workers of Action Cable call `transmit`. The worker pool has 4 threads by default, so two broadcasts can reach a client in the other order; the same holds with the socket of Action Cable.

## Threads and memory

Each cable connection has one thread, the thread of its tunnel, for its whole life. `Config#max_tunnels` (1024 by default, provisional) is the most cable connections of one process, and an initializer of the app may set `Tana.config.max_tunnels`; a connection above the limit gets a 503. The event loop of Action Cable holds thousands of connections on a few threads, so this adapter is for a smaller count of connections per process.

Idle cable connections use about 340 KB and 3 threads per connection behind HAProxy with `http-reuse safe`, and about 111 KB and 1 thread with `http-reuse always` (see `examples/haproxy.cfg`).

## Unverified

- Rails 7.2.
- Browsers other than Chrome. `test_javascript_client_in_chrome` runs `actioncable.js` of the gem in headless Chrome through HAProxy: the page subscribes, performs an action, gets the broadcast and disconnects. The other tests speak the protocol from a Ruby client over HTTP/1.1 through HAProxy: welcome, subscribe, perform, broadcast, unsubscribe, the ping, an unauthorized connection, a refused origin, and a slow consumer. The reconnect of the JavaScript client after a slow-consumer close has no test.
- A pubsub adapter other than async (Redis, PostgreSQL, Solid Cable).
- A server restart with open cable connections (`ActionCable.server.restart`).
- Binary messages (`transmit` with an Array of bytes).
