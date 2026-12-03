# Protocols

Tana serves HTTP/2, HTTP/1.1, HTTP/1.0, WebSockets, and Server-Sent Events on the same listener. Because the server waits for the client's first bytes before writing anything on a connection, it can route HTTP/2 prefaces and HTTP/1.x request lines automatically on both cleartext and TLS sockets.

## Default protocol behavior

When no protocol flags are passed, the default depends on the server mode:

* The threaded server (`Tana::Server`) defaults to HTTP/2 only and answers HTTP/1.x requests with `426 Upgrade Required`.
* The fiber reactor (`--reactor` or `config.mode = :reactor`) accepts both HTTP/1.1 and HTTP/2.
* `Rackup::Handler::Tana` (`rails server -u tana` and `rackup -s tana`) enables HTTP/1.1 by default (`Http1: true`) in both modes so local browsers and tools work immediately.

TCP listeners use TLS 1.3 when `--tls-cert` and `--tls-key` are supplied. UNIX sockets remain cleartext, so `--h2` (HTTP/2 over TLS) requires a TCP or inherited file-descriptor listener.

## Explicit protocol flags

Explicit flags override mode defaults in both threaded and reactor modes.

| Flags | Accepted protocols |
|---|---|
| `--h1` | HTTP/1.1 and HTTP/1.0 |
| `--h2c` | Cleartext HTTP/2 |
| `--h2` | HTTP/2 over TLS |
| `--h1 --h2c` | HTTP/1.1 and HTTP/2 over cleartext |
| `--h1 --h2` | HTTP/1.1 and HTTP/2 over TLS |
| `--h1-websocket` | HTTP/2, plus HTTP/1.1 for WebSocket upgrades only (other HTTP/1.x requests get 426) |

For example, to serve both HTTP/1.1 and HTTP/2 over TLS on the same port:

```sh
tana serve config.ru --h1 --h2 --tls-cert chain.pem --tls-key key.pem
```

You can make the same selection in `config/tana.rb` with `config.protocol`. Command-line flags take precedence over `config.protocol`, and leaving it `nil` keeps the mode defaults.

| `config.protocol` | Equivalent flags |
|---|---|
| `:h1` | `--h1` |
| `:h2` (or `:h2c`) | `--h2c` on cleartext listeners, or `--h2` on TLS listeners |
| `:both` | `--h1 --h2c` or `--h1 --h2` |
| `:h1_websocket` | `--h1-websocket` |

```ruby
Tana.configure do |config|
  config.protocol = :h1
end
```

Setting `config.http1 = true` without setting `config.protocol` adds HTTP/1.1 support to the threaded server's default HTTP/2 listener.

## ALPN on TLS listeners

On TLS listeners, ALPN selects `h2` when offered by the client and permitted by the configured protocol. When explicit protocol flags are set, ALPN selects only enabled protocols and rejects offers with no overlap. By default (with no explicit protocol flags), ALPN accepts `http/1.1` for clients that omit `h2` so they receive a readable 426 response after the handshake completes. Clients that omit the ALPN extension altogether (such as HAProxy with `proto h2` over TLS) are dispatched by their first bytes.

See [TLS policy](../policy/tls.md) for the exact TLS 1.3 and ALPN rules.

## WebSockets and Server-Sent Events

Tana accepts WebSockets over both HTTP/2 (extended `CONNECT` with `:protocol websocket`, per RFC 8441) and HTTP/1.1 (`GET` with `Upgrade: websocket`, per RFC 6455). Internally, HTTP/1.1 upgrades are converted into the same extended `CONNECT` request structure as HTTP/2, so application code handles both protocols through one interface.

Server-Sent Events work over HTTP/2 (`DATA` frames) and HTTP/1.1 (chunked transfer encoding), setting `content-type: text/event-stream; charset=utf-8`, `cache-control: no-cache`, and `x-accel-buffering: no` automatically when using `response.sse`.

## Health checks and benchmarking with protocols

`tana health` sends an HTTP/2 request by default, or HTTP/1.1 with `--h1`. Adding `--tls` (or `--h2`) connects over TLS 1.3 with ALPN `h2` (or `http/1.1` when paired with `--h1`).

`tana tune` benchmarks over cleartext HTTP/2 (`--h2c`) by default and accepts `--h1` for HTTP/1.1. When run with `--h1`, the generated config snippet includes `config.protocol = :h1`.

## Detailed policy rules

* [HTTP/1.1 policy](../policy/http1.md) covers request parsing, chunked framing, trailers, and smuggling defenses.
* [Connection policy](../policy/connection.md) covers HTTP/2 stream state, flow control, flood rate limits, and CVE mitigations.
* [Frame policy](../policy/frame.md), [HPACK policy](../policy/hpack.md), and [Request field policy](../policy/request_fields.md) cover wire-level HTTP/2 validation.
* [WebSocket policy](../policy/websocket.md) covers framing, keepalives, slow-consumer bounds, and `permessage-deflate`.
* [Response policy](../policy/response.md) covers trailers, Server-Sent Events, and file delivery preconditions.
