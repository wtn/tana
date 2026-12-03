# WebSocket policy

`Tana::WebSocket` (frame encoder), `Tana::WebSocket::Decoder` (frame decoder), `Tana::WebSocket::Connection` (transport wrapper), and optional `Tana::WebSocket::Deflate` (`require "tana/websocket/deflate"`, avoiding a default `zlib` load) implement WebSockets against RFC 6455, RFC 8441, and RFC 7692.

## Opening handshake

HTTP/2 WebSockets arrive as extended `CONNECT` requests (`:protocol` `websocket`, RFC 8441 4–5), and HTTP/1.1 `Upgrade: websocket` requests translate into the same form ([http1.md](http1.md)). `Request#websocket?` returns `true`, and `Response#accept_websocket(request, protocol)` sends `:status 200` without `END_STREAM` (or `101 Switching Protocols` on HTTP/1.1) and returns a `Tana::WebSocket::Connection`. Applications using cookie authentication must verify `request["origin"]` before calling `accept_websocket`.

| Rule id | Section | Condition | Response |
|---|---|---|---|
| `RESPONSE-WEBSOCKET-FIELD` | RFC 9110 9.3.6 | Application set `content-length` before calling `accept_websocket`. | Raises `Tana::Error` |
| `WEBSOCKET-VERSION` | RFC 6455 4.2.2 | `sec-websocket-version` is missing or not `13`. | `426` (`sec-websocket-version: 13`) |
| `WEBSOCKET-PROTOCOL` | RFC 6455 4.3 | `sec-websocket-protocol` is not a valid non-empty token list or exceeds 8,192 bytes. | `400` |
| `RESPONSE-WEBSOCKET-PROTOCOL` | RFC 6455 4.2.2 | Subprotocol passed to `accept_websocket` was not offered by the client. | `500` |
| `WEBSOCKET-CLOSED` | RFC 6455 5.5.1 | Application calls `write` or `ping` after sending a Close frame. | Raises `Tana::Error` |

If `accept_websocket` omits `protocol`, Tana omits `sec-websocket-protocol` (note that Chrome aborts connections if it offered subprotocols and none is selected).

## Connection lifecycle and keepalives

Requests carrying `:protocol` run on dedicated `tana-tunnel` threads outside the worker pool, capped at `Config#max_tunnels` (default 1,024, returning `503`, incrementing `refused.tunnel`, and sending `retry-after` when `tunnel_retry_after > 0`).

* `read` returns complete UTF-8 text or `BINARY` messages (or `nil` after close), automatically answering Pings with Pongs, echoing peer Close codes followed by `END_STREAM`, and replying to invalid peer frames with `Decoder.close_code_for(rule)` and the rule id. Streams ending without a Close frame record `close_code = 1006`, and returning from the handler while open calls `close(1000)`.
* `close(code, reason)` sends a Close frame (truncating reasons past 123 bytes on a UTF-8 boundary) and drains incoming frames up to `close_timeout` (default 5 s, `Config#tunnel_close_timeout`). `shutdown(code, reason)` queues a Close frame non-blockingly from another thread.
* Because `read` drives control frames and keepalives, connections must run a `read` loop: after `idle_timeout` seconds without incoming peer bytes (default 30 s via `Config#tunnel_idle_timeout`, or `0` to disable), `read` sends a Ping and closes with `1001` (`TIMEOUT-TUNNEL`, incrementing `timeout.tunnel`) if no bytes arrive within `pong_timeout` (default 10 s, `Config#tunnel_pong_timeout`). Set `tunnel_idle_timeout` below upstream proxy tunnel timeouts.

## Blocking `write` versus non-blocking `enqueue`

| Aspect | `write`, `write_binary`, `<<` | `enqueue`, `enqueue_binary` |
|---|---|---|
| Window available | Sends immediately on caller thread | Sends immediately via `send_some` |
| Window or `output_high_water` full | Blocks caller thread (backpressure) | Queues remaining bytes in outbox and wakes `read` thread |
| Stalled reader | Blocks until `write_timeout` or disconnect | Terminates slow consumer past `max_pending_bytes` (default 1 MiB) |
| Post-close behavior | Raises `WEBSOCKET-CLOSED` | Returns `false` |

Both paths serialize under the connection write mutex. Calling `write` or `flush` drains any queued outbox bytes first, and control frames queue behind partial outbox frames so frames never interleave. Exceeding `max_pending_bytes` (`Config#tunnel_max_pending_bytes`) drops the outbox, sets `error = "WEBSOCKET-SLOW-CONSUMER"` and `close_code = 1008`, increments `tunnel.slow`, and sends Close `1008` (`SLOW-CONSUMER`) if at a frame boundary with window room or resets the stream with `CANCEL` otherwise.

## Framing and `permessage-deflate` rules

`Deflate.negotiate(request["sec-websocket-extensions"])` selects the first valid `permessage-deflate` offer (declining unknown/duplicate parameters and `server_max_window_bits=8`) and replies with `server_no_context_takeover; client_no_context_takeover` to avoid retaining per-connection deflate history. Outbound messages `>= 64` bytes compress with `Zlib::FULL_FLUSH`, while inbound messages inflate in 256-byte slices to enforce `max_message_size` before UTF-8 validation.

| Rule id | Section | Condition | Response / Close code |
|---|---|---|---|
| `WEBSOCKET-EXTENSIONS` | RFC 6455 9.1 | Malformed `sec-websocket-extensions` syntax or `> 1,024` bytes. | `400` |
| `WEBSOCKET-RSV` | RFC 6455 5.2, RFC 7692 6 | `RSV1..3` set without negotiation, or `RSV1` set on continuation/control frames. | `1002` |
| `WEBSOCKET-OPCODE` | RFC 6455 5.2 | Reserved opcode (`0x3..0x7` or `0xB..0xF`). | `1002` |
| `WEBSOCKET-MASK` | RFC 6455 5.1 | Unmasked client frame (or masked server frame when `masked: false`; CRuby uses `IO::Buffer#xor!` for `>= 64`-byte non-overlapping payloads). | `1002` |
| `WEBSOCKET-CONTROL-FRAGMENTED`, `WEBSOCKET-CONTROL-LENGTH` | RFC 6455 5.5 | Control frame without `FIN` or payload `> 125` bytes. | `1002` |
| `WEBSOCKET-LENGTH` | RFC 6455 5.2 | Non-minimal length encoding or high bit set on 64-bit length. | `1002` |
| `WEBSOCKET-CONTINUATION` | RFC 6455 5.4 | Unexpected continuation frame or new data frame mid-fragment. | `1002` |
| `WEBSOCKET-CLOSE` | RFC 6455 5.5.1, 7.4 | 1-byte Close payload or invalid status code (allows `1000..1003`, `1007..1014`, and `3000..4999`; empty Close reports `1005`). | `1002` (or raises on outbound) |
| `WEBSOCKET-UTF8` | RFC 6455 5.6, 8.1 | Invalid UTF-8 in text message (checked incrementally across fragments) or Close reason. | `1007` (or raises on outbound) |
| `WEBSOCKET-DEFLATE` | RFC 7692 7.2.2 | Compressed payload fails raw DEFLATE inflation. | `1007` |
| `WEBSOCKET-MESSAGE-LENGTH` | RFC 6455 10.4 (narrowed) | Total fragment or inflated length exceeds `max_message_size` (default 1 MiB). | `1009` |
| `TIMEOUT-MESSAGE` | RFC 6455 10.4 (narrowed) | Unfinished multi-frame message falls below `min_body_rate` over `body_rate_period`. | `1008` |
| `LIMIT-MESSAGE-BUFFER` | RFC 6455 10.4 (narrowed) | Unfinished message bytes above 64 KiB exceed server or per-address `max_buffered_body_bytes`. | `1013` |

## Captures and Autobahn

* `chrome-websocket.txt` (`test/websocket/test_websocket_captures.rb`) verifies Chrome 158 over HAProxy 3 extended `CONNECT` with `permessage-deflate` and 200 KB fragmented masked frames.
* Autobahn Testsuite 25.10 (`test/integration/test_autobahn.rb`, 517 cases per mode with `permessage-deflate` and 20 MiB max message size) passes every case across threaded and reactor modes (`OK` on all UTF-8 `6.*`, large payload `9.*`, and deflate `12.*`/`13.*` suites, with 3 `INFORMATIONAL` entries).

## Unverified

* Parallel non-GVL thread stress for `enqueue` + deflate, Firefox/Safari raw WebSocket wire captures, `permessage-deflate` throughput benchmarks, and upstream extended `CONNECT` support in nginx releases newer than 1.31 remain unverified.
