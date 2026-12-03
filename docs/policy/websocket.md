# WebSocket policy

This document covers the rules of `Tana::WebSocket` (the frame writer) and `Tana::WebSocket::Decoder` (the frame reader), compared against RFC 6455 (sections 5.1, 5.2, 5.4, 5.5, 7.4, and 8.1), RFC 8441 (sections 4 and 5), and RFC 7692 (sections 5, 6, and 7). When `Decoder#next_event` raises a `Tana::Error`, it carries one of the rule ids below, and `Decoder.close_code_for(rule)` returns the Close status code used to terminate the connection.

The core codec performs no I/O. `Tana::WebSocket::Connection` provides a message-level interface over a request transport and is returned by `Tana::Response#accept_websocket`. `permessage-deflate` (RFC 7692) lives in `Tana::WebSocket::Deflate`, which is required separately so that the core codec does not load `zlib`. Without it, `RSV1` remains reserved and `sec-websocket-extensions` is ignored.

## Opening handshake (RFC 8441)

Over HTTP/2, a WebSocket arrives as an extended `CONNECT` request carrying `:method` `CONNECT`, `:protocol` `websocket`, `:scheme`, `:path`, and `:authority` (RFC 8441 sections 4 and 5). HTTP/1.1 WebSocket upgrades are translated into the same form (`docs/policy/http1.md`). `Tana::Request#websocket?` returns `true` for these requests. Calling `Tana::Response#accept_websocket(request, protocol)` sends `:status 200` without `END_STREAM` (or `101 Switching Protocols` on HTTP/1.1) and returns the connection. On HTTP/2, there is no `sec-websocket-key` or `sec-websocket-accept` processing (RFC 8441 section 5), and `END_STREAM` closes the tunnel in each direction.

| Rule id | Section | Condition | Response |
|---|---|---|---|
| `RESPONSE-WEBSOCKET-FIELD` | RFC 9110 9.3.6 | The application set `content-length` on the response before calling `accept_websocket`. | Raises `Tana::Error` in the app |
| `WEBSOCKET-VERSION` | RFC 6455 4.2.2 | `sec-websocket-version` is missing or is not `13` (`Tana::Request#websocket?` is still `true`, and `accept_websocket` raises). | `:status 426` with `sec-websocket-version: 13` and the rule id as the body |
| `WEBSOCKET-PROTOCOL` | RFC 6455 4.3 (`1#token`) | `sec-websocket-protocol` is not a valid token list (including empty list elements); raised by `Tana::Request#websocket_protocols`. Also a value longer than 8,192 bytes. | `:status 400` |
| `RESPONSE-WEBSOCKET-PROTOCOL` | RFC 6455 4.2.2 | The application passed a subprotocol to `accept_websocket` that the client did not offer. | `:status 500` (application error) |
| `WEBSOCKET-CLOSED` | RFC 6455 5.5.1 | The application tries to send a message or Ping after sending a Close frame. | Raises `Tana::Error` in the app |

Tana returns 426 (Upgrade Required) with `sec-websocket-version: 13` for an unsupported WebSocket version over HTTP/1.1 or HTTP/2.

For subprotocols, `Tana::Request#websocket_protocols` returns the tokens offered by the client. Passing one to `accept_websocket` sets `sec-websocket-protocol` on the response. If none is passed, Tana omits `sec-websocket-protocol` and leaves the choice to the client (note that Chrome fails the connection if the server selects none of the subprotocols offered by the page).

Tana does not check the `origin` header automatically. Because browsers include cookies on cross-origin WebSocket handshakes, any application that authenticates with cookies should verify `origin` before calling `accept_websocket`. Extended `CONNECT` requests with other `:protocol` values are dispatched to the application on a tunnel thread like ordinary requests.

## Connection behavior and outbound validation

* `read` returns the next complete message (a UTF-8 `String` for text or a `BINARY` `String` for binary), or `nil` once the connection closes. It automatically replies to incoming Pings with a matching Pong (RFC 6455 5.5.2 and 5.5.3) and ignores Pongs.
* An incoming Close frame is answered with a Close frame echoing the status code (with no reason) followed by `END_STREAM` (RFC 6455 5.5.1). `close_code` and `close_reason` record the peer's code and reason.
* `close(code, reason)` sends a Close frame, drains incoming frames until the peer's Close frame arrives (ignoring any Pings received while waiting), and sends `END_STREAM`. Any data messages arriving in between are discarded. If the peer's Close frame does not arrive within `close_timeout` seconds (default 5), the stream closes anyway and `close_code` stays 1006.
* `write` and `enqueue` validate UTF-8 before framing text messages; invalid text or close reasons raise `WEBSOCKET-UTF8`, and invalid status codes raise `WEBSOCKET-CLOSE`. Close reasons longer than 123 bytes are truncated at a UTF-8 character boundary so the frame payload stays within the 125-byte control-frame limit.
* If the peer sends an invalid frame, Tana replies with a Close frame using `Decoder.close_code_for(rule)` and the rule id as the reason, followed by `END_STREAM`. `error` records the rule id and `read` returns `nil`.
* If a stream ends or resets without a Close frame, `close_code` is set to 1006 (abnormal closure per RFC 6455 7.4.1).
* If the application returns while the connection is still open, the server calls `close(1000)`.
* For keepalive, after `idle_timeout` seconds (default 30) with no bytes received from the peer, `read` sends an empty Ping. Any incoming bytes (a Pong or any other frame) reset the timer; waking the reading thread to flush outbound data does not. If no bytes arrive within `pong_timeout` seconds after the Ping (default 10), Tana closes the connection with status code 1001 and reason `TIMEOUT-TUNNEL`, sets `error` to `TIMEOUT-TUNNEL`, and increments `timeout.tunnel` by 1. Server defaults are `Config#tunnel_idle_timeout`, `Config#tunnel_pong_timeout`, and `Config#tunnel_close_timeout` (all provisional), and each can be overridden per connection after `accept_websocket` (setting `idle_timeout` to 0 disables Pings). `idle_timeout` should be shorter than any upstream proxy tunnel timeout (such as HAProxy's `timeout tunnel`) so Pings arrive before the proxy drops the tunnel.

## Two ways to send

| Behavior | `write`, `write_binary` | `enqueue`, `enqueue_binary` |
|---|---|---|
| Send window available | Sends directly on the calling thread | Sends directly on the calling thread |
| No send window available | Blocks waiting for the peer, providing backpressure (also waits for space on large messages) | Returns immediately and queues remaining bytes in the connection's outbox |
| Peer stops reading | Caller blocks until the stream ends | Closes the connection as a slow consumer once queued bytes exceed `max_pending_bytes` |
| Return value / failure | Raises `WEBSOCKET-CLOSED` after close | Returns `false` after close or on slow-consumer termination |

Both methods are thread-safe and preserve the order in which callers acquire the connection's write mutex. Calling `write` after `enqueue` flushes any queued bytes first (waiting on the peer if needed).

`socket << "one" << "two"` sends two UTF-8 text messages. Each `<<` calls `write` and returns the connection. `flush` returns the connection after handing queued bytes to the transport, waiting for the send window if needed. It sends no extra frame and leaves closed connections and connections marked for slow-consumer termination alone.

* `enqueue` passes the frame to the transport via `send_some`, which writes whatever the stream and connection windows permit (returning 0 if the HTTP/2 connection's output exceeds `Config#output_high_water`). Any remaining bytes go into the outbox and wake the reading thread, which flushes queued bytes before blocking in `read` and wakes whenever `WINDOW_UPDATE` arrives or connection output drains below the high-water mark. Therefore, any connection using `enqueue` must keep a `read` loop running (just as keepalive requires).
* Once `enqueue` has been used on a connection, Pongs, keepalive Pings, and Close frames are queued behind pending outbound bytes so control frames are never interleaved mid-frame.
* `max_pending_bytes` defaults to 1,048,576 (`Config#tunnel_max_pending_bytes`, provisional) and can be changed per connection. This limit counts bytes held in the outbox (excluding bytes already handed to the HTTP/2 engine). A single enqueued frame that exceeds the budget immediately triggers `SLOW-CONSUMER`.
* When a peer triggers the slow-consumer limit, queued bytes are dropped, `error` is set to `WEBSOCKET-SLOW-CONSUMER`, `close_code` is set to 1008, and `tunnel.slow` increments by 1. If no frame is partially sent and window space allows, Tana sends a Close frame with code 1008 and reason `SLOW-CONSUMER` and closes the stream; otherwise (the common case when the window is full), Tana resets the stream with `CANCEL` so it does not corrupt a half-sent data frame.
* Tana uses close code 1008 for slow consumers. RFC 6455 7.4.1 defines 1008 as a policy violation and a generic status code when no more specific code fits. By contrast, IANA's 1013 ("Try Again Later") signals server overload while here the client stopped reading.
* When closing a connection that still has queued outbound bytes (due to a peer Close, timeout, or protocol error), Tana makes one last attempt to flush into available window space; any bytes that do not fit are dropped and the stream is reset with `CANCEL`.
* `shutdown(code, reason)` queues the Close frame and returns immediately, allowing another thread to initiate closure while the reading thread waits for the peer's Close frame or `close_timeout`.

## In the server

Requests carrying `:protocol` are dispatched at the end of their `HEADERS` frame onto a dedicated `tana-tunnel` thread outside the regular worker pool. `Config#max_tunnels` (default 1024, provisional) caps concurrent tunnels; requests above the limit receive `:status 503`, increment `refused.tunnel`, and include a `retry-after` header if `Config#tunnel_retry_after` is above 0. On macOS behind HAProxy, an idle Action Cable tunnel uses roughly 111 KB of RSS with `http-reuse always` or 340 KB with HAProxy's default reuse setting (`docs/policy/action_cable.md`). Tunnel writes use `write_timeout`. Tunnels skip minimum body-rate checks. Because Pings, Pongs, Close frames, and keepalives are driven by `read`, an application that only writes to a WebSocket without calling `read` will neither send keepalives nor process peer Close frames.

## `permessage-deflate` (RFC 7692)

To enable compression, require `tana/websocket/deflate`, call `Tana::WebSocket::Deflate.negotiate(request["sec-websocket-extensions"])`, and pass the returned extension (or `nil`) as the fourth argument to `accept_websocket`. Neither `tana/response` nor the core codec loads `zlib`.

Under RFC 7692 sections 5 and 7, `negotiate` picks the first supported `permessage-deflate` offer and replies with `permessage-deflate; server_no_context_takeover; client_no_context_takeover` (plus `server_max_window_bits=N` if requested). An offer is skipped if it contains unknown parameters, duplicate parameters, a value on a `no_context_takeover` parameter, `server_max_window_bits` outside 9–15 (or without a value), or `client_max_window_bits` outside 8–15. `server_max_window_bits=8` is declined because `zlib` does not support a 256-byte raw deflate window. If no offer is usable, `negotiate` returns `nil` and compression is disabled. Chrome 158 offers `permessage-deflate; client_max_window_bits` (`chrome-websocket.txt`).

Under RFC 7692 sections 6 and 7.2, `RSV1` on the first frame of a text or binary message marks it as compressed. Outbound messages of 64 bytes or more are compressed in a single frame with an empty window (`Zlib::FULL_FLUSH`), while shorter messages and control frames are sent uncompressed. Inbound compressed messages are inflated after their final frame (appending `0x00 0x00 0xff 0xff`) using a single stream inflater that resets after a final DEFLATE block (RFC 7692 7.2.3.4), handling clients both with and without context takeover (RFC 7692 7.2.3.2).

| Rule id | Section | Condition | Response |
|---|---|---|---|
| `WEBSOCKET-EXTENSIONS` | RFC 6455 9.1 | `sec-websocket-extensions` is not a syntactically valid list of extension names and `;` parameters (the entire header is validated after finding a usable offer as well), or is longer than 1,024 bytes. | `:status 400` |
| `WEBSOCKET-RSV` | RFC 7692 section 6 | The compressed bit is set on a continuation or control frame, or when no extension was negotiated. | Close code 1002 |
| `WEBSOCKET-DEFLATE` | RFC 7692 7.2.2 | A compressed message fails to inflate. | Close code 1007 |
| `WEBSOCKET-MESSAGE-LENGTH` | RFC 6455 10.4 | Inflated output exceeds the message size limit. Compressed input is fed to `zlib` in 256-byte slices and checked after each slice so memory past the limit is bounded to one slice. | Close code 1009 |

Because RFC 7692 does not assign a status code for decompression failures, Tana uses 1007. Compressed text messages are validated as UTF-8 after inflation. Disabling server context takeover avoids holding per-connection deflate history in memory, at the cost of somewhat larger output when consecutive messages repeat similar content.

## Proxies and captures

* In `chrome-websocket.txt` (headless Chrome 158 through HAProxy 3, asserted in `test/websocket/test_websocket_captures.rb`), HAProxy sends `:method: CONNECT`, `:scheme: https` (on a cleartext hop), `:authority`, `:path: /cable`, `:protocol: websocket`, `sec-websocket-version: 13`, `sec-websocket-key`, `origin`, and `sec-websocket-extensions: permessage-deflate; client_max_window_bits`, omitting `upgrade`, `connection`, and `host`. Chrome masks all frames, fragments a 200,000-byte text message across three frames, sends empty text messages with an empty payload, and closes with the page's status code and reason (`1000`, `done`).
* When a page offers subprotocols and the server selects none, Chrome aborts the connection (observed during capture testing when HAProxy closed the stream with no frames from Chrome).
* See `examples/haproxy.cfg`, `examples/nginx.conf`, and `examples/Caddyfile` for reverse proxy WebSocket configurations.

## Autobahn conformance

Tana runs the full Autobahn Testsuite (25.10) over HTTP/1.1 with `permessage-deflate` enabled and `max_message_size = 20_971_520` against both `tana-threaded` and `tana-reactor` (517 cases per mode). With incremental UTF-8 validation in place, UTF-8 cases (`6.*`: 145/145, including 6.4.1 through 6.4.4 closing with 1007), `permessage-deflate` cases (`12.*`: 90/90 and `13.*`: 126/126), and large payload cases (`9.*`: 54/54) all pass as `OK`. The only non-`OK` entries across the suite are the three `INFORMATIONAL` cases (7.1.6, 7.13.1, and 7.13.2).

## Rules of RFC 6455 as written

| Rule id | Section | Condition | Close code |
|---|---|---|---|
| `WEBSOCKET-RSV` | RFC 6455 5.2 | `RSV1`, `RSV2`, or `RSV3` is set when no extension is negotiated. | 1002 |
| `WEBSOCKET-OPCODE` | RFC 6455 5.2 | Opcode is in `0x3-0x7` or `0xB-0xF`. | 1002 |
| `WEBSOCKET-MASK` | RFC 6455 5.1 | A client frame is unmasked, or (when `masked` is `false`) a server frame is masked. | 1002 |
| `WEBSOCKET-CONTROL-FRAGMENTED` | RFC 6455 5.5 | A Close, Ping, or Pong frame does not have the `FIN` bit set. | 1002 |
| `WEBSOCKET-CONTROL-LENGTH` | RFC 6455 5.5 | A control frame payload exceeds 125 bytes. | 1002 |
| `WEBSOCKET-LENGTH` | RFC 6455 5.2 | Non-minimal length encoding (payload below 126 encoded in 2 bytes, payload below 65,536 encoded in 8 bytes) or the high bit of an 8-byte length is set. | 1002 |
| `WEBSOCKET-CONTINUATION` | RFC 6455 5.4 | A continuation frame arrives with no fragmented message in progress, or a text or binary frame arrives mid-fragment. | 1002 |
| `WEBSOCKET-CLOSE` | RFC 6455 5.5.1, 7.4.1, 7.4.2 | A Close frame has a 1-byte body, or carries a disallowed status code (below 1000, 1004, 1005, 1006, 1015, 1016–2999, or above 4999). | 1002 |
| `WEBSOCKET-UTF8` | RFC 6455 5.6, 8.1, 5.5.1 | A text message or Close reason is not valid UTF-8. | 1007 |

Control frames interleaved between fragments of a message are yielded as separate events (RFC 6455 5.5). A Close frame with an empty body is valid and reported as status code 1005 (RFC 6455 7.4.1), whereas a 1-byte Close body raises `WEBSOCKET-CLOSE`. Tana never writes 1005, 1006, or 1015 on the wire; passing 1005 to `Tana::WebSocket.append_close` produces an empty Close frame.

## Narrower than RFC 6455

| Rule id | Section narrowed | Condition | Close code |
|---|---|---|---|
| `WEBSOCKET-MESSAGE-LENGTH` | RFC 6455 10.4 | The combined length of all fragments in a message exceeds the decoder limit (default 1,048,576 bytes). Checked as soon as each frame header arrives; control frames do not count. | 1009 |
| `TIMEOUT-MESSAGE` | RFC 6455 10.4 | An unfinished message arrives below `min_body_rate` over `body_rate_period` of waiting. An idle connection between messages has no such limit. | 1008 |
| `LIMIT-MESSAGE-BUFFER` | RFC 6455 10.4 | The bytes of an unfinished message above 65,536 do not fit in the body budget of the server or of the client address. | 1013 |

The limit applies to total reassembled message size: any fragment header whose length would push the sum over the limit is rejected immediately before reading its payload. The 1,048,576-byte default is provisional and matches the server's body buffer limit.

## Choices

* Uncompressed text is validated incrementally as bytes arrive, so multi-byte UTF-8 characters can span socket reads and continuation frames while interleaved control frames preserve partial character state. Invalid byte sequences or an incomplete character at the end of a message close the connection with code 1007 (RFC 6455 sections 5.6 and 8.1).
* Close status codes 1012, 1013, and 1014 are accepted. Although RFC 6455 7.4.1 only lists 1000–1011 and 1015, these three were registered later with IANA (Service Restart, Try Again Later, and Bad Gateway).
* On CRuby, frame masking uses `IO::Buffer#xor!` for payloads of at least 64 bytes when the key and payload do not overlap. Smaller payloads, overlapping keys and other Ruby engines use a byte loop.
* `Tana::WebSocket.append_masked` is provided for the test client; servers always send unmasked frames (RFC 6455 5.1).

## Unverified

* `test_enqueue_from_several_threads_with_deflate` verifies concurrent `enqueue` calls with `permessage-deflate` across 8 threads, though on CRuby the test also passes without mutex protection around framing, so it does not independently prove thread safety under parallel execution.
* Firefox and Safari WebSocket captures have not been recorded (including their `sec-websocket-extensions` offers, Ping/Pong behavior, or navigation-triggered closes).
* IANA registry entries for close codes 1012, 1013, and 1014 come from design review and have not been checked directly against the registry.
* Compression ratios, throughput for `permessage-deflate` under CRuby and Spinel, the 64-byte compression threshold, and the default message size limit have not been benchmarked.
* It has not been verified whether newer nginx releases support upstream extended `CONNECT` (observations reflect nginx 1.31).
