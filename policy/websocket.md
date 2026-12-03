# WebSocket policy

The rules of `Tana::WebSocket` (the frame writer) and `Tana::WebSocket::Decoder` (the frame reader). A `Tana::Error` from `Decoder#next_event` carries the rule id of one entry below, and `Decoder.close_code_for(rule)` gives the status code of the Close frame that ends the connection. The text of RFC 6455 sections 5.1, 5.2, 5.4, 5.5, 7.4 and 8.1 was compared on 2026-12-03.

The codec has no IO. `Tana::WebSocket::Connection` is the message-level object over the transport of a request, and `Tana::Response#accept_websocket` returns one. permessage-deflate (RFC 7692) is `Tana::WebSocket::Deflate`, a separate require that loads zlib; without it RSV1 is a reserved bit and Tana does not answer the `sec-websocket-extensions` field of the request. The text of RFC 8441 sections 4 and 5 and of RFC 7692 sections 5, 6 and 7 was compared on 2026-12-03.

## The opening (RFC 8441)

A WebSocket reaches Tana as an extended CONNECT request: `:method` CONNECT and `:protocol` websocket, with `:scheme`, `:path` and `:authority` (RFC 8441 sections 4 and 5). `Tana::Request#websocket?` is true for such a request. The app calls `Tana::Response#accept_websocket(request, protocol)`, which sends `:status 200` with no END_STREAM and returns the connection. There is no `sec-websocket-key` processing and no `sec-websocket-accept` field (RFC 8441 section 5: the processing "has been superseded by the :protocol pseudo-header field"). END_STREAM is the close of the connection, in each direction.

| Rule id | Section | Condition | Response |
|---|---|---|---|
| `RESPONSE-WEBSOCKET-FIELD` | RFC 9110 9.3.6 | The app set `content-length` on the response before `accept_websocket`. | the error is raised in the app |
| `WEBSOCKET-VERSION` | RFC 6455 4.2.2 | `sec-websocket-version` is absent or is not `13`. `Tana::Request#websocket?` is true for such a request, and `accept_websocket` raises. | `:status 400` with `sec-websocket-version: 13` and the rule id as the body |
| `WEBSOCKET-PROTOCOL` | RFC 6455 4.3 (`1#token`) | `sec-websocket-protocol` of the request is not a list of tokens. An empty list element is in this rule. `Tana::Request#websocket_protocols` raises. | `:status 400` |
| `RESPONSE-WEBSOCKET-PROTOCOL` | RFC 6455 4.2.2 | The app passed a subprotocol to `accept_websocket` that the client did not offer. | `:status 500`, as for an app error |
| `WEBSOCKET-CLOSED` | RFC 6455 5.5.1 | The app writes a message or a Ping after the Close frame was sent ("The application MUST NOT send any more data frames after sending a Close frame"). | the error is raised in the app |

RFC 6455 4.2.2 names 426 (Upgrade Required) as an example of the status for another version; Tana answers 400, because an HTTP/2 request has no upgrade. The field `sec-websocket-version: 13` in the answer states the version Tana speaks.

Subprotocols: `Tana::Request#websocket_protocols` returns the tokens the client offered. The app passes one of them to `accept_websocket`, and Tana sets `sec-websocket-protocol` on the response. With no subprotocol passed, Tana sends no `sec-websocket-protocol` field and the client decides: Chrome 158 fails a WebSocket whose answer selects none of the subprotocols the page offered.

Origin: Tana does not check the `origin` field. A browser sends the cookies of the site on a WebSocket handshake from a page of another site, so an app that authenticates by cookie checks `origin` before `accept_websocket`. An extended CONNECT request with another `:protocol` value reaches the app like a request, on a tunnel thread.

## The connection

- `read` returns the next message, a UTF-8 String for text and a BINARY String for binary, and nil after the end. `read` answers a Ping with a Pong that has the same payload (RFC 6455 5.5.2 and 5.5.3) and drops a Pong.
- A Close frame of the peer is answered with a Close frame that has the same status code and no reason, then END_STREAM (RFC 6455 5.5.1). `close_code` and `close_reason` have the code and the reason of the peer.
- `close(code, reason)` sends a Close frame, reads up to the Close frame of the peer and sends END_STREAM. Messages that arrive in between are dropped. The wait for the Close frame of the peer ends after `close_timeout` seconds (5 by default), and the stream is then ended with no Close frame from the peer; `close_code` stays 1006.
- A frame outside the rules below is answered with a Close frame whose status code is `Decoder.close_code_for(rule)` and whose reason is the rule id, then END_STREAM. `error` has the rule id, and `read` returns nil.
- A stream that ends or is reset with no Close frame gives `close_code` 1006, which RFC 6455 7.4.1 designates for a connection "closed abnormally".
- When the app returns with the connection open, the server calls `close` with the status code 1000.
- Keepalive: after `idle_timeout` seconds (30 by default) with no bytes from the peer, `read` sends a Ping with no payload. Bytes of the peer, a Pong or another frame, restart the wait. With no bytes in the `pong_timeout` seconds after the Ping (10 by default), the connection is closed with the status code 1001 and the reason `TIMEOUT-TUNNEL`, `error` is `TIMEOUT-TUNNEL`, and the server adds 1 to the counter `timeout.tunnel`. The defaults are `Config#tunnel_idle_timeout`, `Config#tunnel_pong_timeout` and `Config#tunnel_close_timeout` of the server, and the three accessors of the connection change them for one connection after `accept_websocket`; an `idle_timeout` of 0 sends no Ping. The values are provisional. The idle timeout has to be below the tunnel timeout of the proxy, which is `timeout tunnel` in HAProxy, so that the Ping arrives before the proxy ends the tunnel.

## Two ways to send

| | `write`, `write_binary` | `enqueue`, `enqueue_binary` |
|---|---|---|
| With send window | sends on the calling thread | sends on the calling thread |
| With no send window | waits for the peer, which gives the app backpressure | returns at once; the bytes are held for the connection |
| A peer that does not read | the caller waits until the stream ends | the connection is closed as a slow consumer when more than `max_pending_bytes` are held |
| Result | raises `WEBSOCKET-CLOSED` after the Close frame | `false` after the close and for a slow consumer |

Both may be called from each thread, and frames keep the order in which the calls took the write mutex of the connection. A `write` after an `enqueue` first sends the held bytes, waiting for the peer.

- `enqueue` gives the frame to the transport with `send_some`, which takes what the stream window and the connection window allow and returns 0 when the output of the HTTP/2 connection is above `Config#output_high_water`. The rest goes to the outbox of the connection, and the thread that reads the connection is woken. That thread sends held bytes before each wait in `read`, and is woken by a WINDOW_UPDATE for the stream or the connection, and by the output of the connection being taken after `send_some` found it above the high water mark. A connection that `enqueue` is used on needs a `read` going, as the keepalive does.
- After the first `enqueue` on a connection, a Pong, the keepalive Ping and a Close frame go behind the held bytes and do not wait for the peer, so that no control frame lands inside a data frame that is partly sent.
- `max_pending_bytes` is 1048576 by default (`Config#tunnel_max_pending_bytes`, provisional), with an accessor on the connection. The bound counts the bytes in the outbox; bytes that the engine took are outside the bound.
- A slow consumer: the held bytes are dropped, `error` is `WEBSOCKET-SLOW-CONSUMER`, `close_code` is 1008, and the server adds 1 to the counter `tunnel.slow`. When no frame is partly sent and the window takes the Close frame, the peer gets a Close frame with 1008 and the reason `SLOW-CONSUMER`, and the stream ends. When a frame is partly sent, or the window does not take the Close frame, the stream is reset with CANCEL: a Close frame after half a data frame would be read as payload of the data frame, so none is sent, and the peer sees the reset. With no window the reset is the common case.
- 1008 and not 1013: RFC 6455 section 7.4.1 defines 1008 for an endpoint that "has received a message that violates its policy" and calls 1008 "a generic status code that can be returned when there is no other more suitable status code" (text read 2026-12-03). The slow peer sent no such message, so 1008 is used in its generic sense. 1013 (Try Again Later) is in the IANA registry, which was not read here; the name says the server is the overloaded side, and here the client is the slow side.
- At the close of a connection with held bytes (the Close frame of the peer, a timeout, a protocol error), the window gets one more chance; bytes that the window does not take are dropped and the stream is reset with CANCEL.
- `shutdown(code, reason)` sends the Close frame and returns, for a close from a thread other than the reading thread; `read` on the reading thread then ends the connection when the Close frame of the peer arrives or `close_timeout` passes.
- A wake of the reading thread does not restart the time of the keepalive.

## In the server

A request with `:protocol` is dispatched at the end of its HEADERS frame, on a thread of its own named `tana-tunnel`, outside the pool. `Config#max_tunnels` (1024, provisional) is the most tunnels at one time; a tunnel costs about 111 KB of RSS behind HAProxy with `http-reuse always` and about 340 KB with the default of HAProxy (macOS, an idle Action Cable connection, `policy/action_cable.md`); a request above the limit gets `:status 503` and the counter `refused.tunnel`, with a `retry-after` field when `Config#tunnel_retry_after` is above 0. The minimum body rate and the write timeout do not apply to a tunnel. A Ping, a Pong and the Close frame of the peer are processed in `read`, and the keepalive runs there. An app that holds a WebSocket keeps a `read` going; a tunnel that the app only writes to gets no keepalive and does not answer the Close frame of the peer.

## permessage-deflate (RFC 7692)

`require "tana/websocket/deflate"`. The app calls `Tana::WebSocket::Deflate.negotiate(request["sec-websocket-extensions"])` and passes the result, an extension or nil, as the fourth argument of `accept_websocket`. `tana/response` and the codec load no zlib.

Negotiation (RFC 7692 sections 5 and 7): `negotiate` takes the first `permessage-deflate` offer that Tana supports and answers `permessage-deflate; server_no_context_takeover; client_no_context_takeover`, with `server_max_window_bits=N` when the offer has the parameter. An offer is declined, and the next offer is tried, when it has a parameter other than the four of RFC 7692 7.1, a parameter twice, a value on a `no_context_takeover` parameter, `server_max_window_bits` with no value or outside 9 to 15, or `client_max_window_bits` with a value outside 8 to 15. `server_max_window_bits=8` is declined because zlib has no raw window of 256 bytes. With no usable offer `negotiate` returns nil and the connection has no compression. Chrome 158 offers `permessage-deflate; client_max_window_bits` (`chrome-websocket.txt`).

Messages (RFC 7692 section 6 and 7.2): the compressed bit is RSV1 of the first frame of a text or binary message. Tana sends a message of 64 bytes or more compressed, in one frame, each message with an empty window (`Zlib::FULL_FLUSH`), and sends a shorter message and each control frame as it is. A received compressed message is inflated after its last frame, with 0x00 0x00 0xff 0xff appended, by one inflater that reads the messages of the connection as one stream; this is right for a client with and without context takeover (RFC 7692 7.2.3.2).

| Rule id | Section | Condition | Response |
|---|---|---|---|
| `WEBSOCKET-EXTENSIONS` | RFC 6455 9.1 | `sec-websocket-extensions` is not a list of extension names with `;` parameters. The whole value is checked, after a usable offer as well. | `:status 400` |
| `WEBSOCKET-RSV` | RFC 7692 section 6 | The compressed bit is set on a continuation frame or on a control frame, or with no extension in use. | Close code 1002 |
| `WEBSOCKET-DEFLATE` | RFC 7692 7.2.2 | A compressed message does not inflate. | Close code 1007 |
| `WEBSOCKET-MESSAGE-LENGTH` | RFC 6455 10.4 | A message is longer than the limit after inflation. The compressed bytes are given to zlib in slices of 1024 bytes and the size is checked after each slice, so the memory used past the limit is bounded by one slice of output. | Close code 1009 |

Choices: 1007 for a message that does not inflate (RFC 7692 names no status code). The text of a compressed text message is checked as UTF-8 after inflation. No context takeover in the direction of the server, so the deflater of a connection holds no history between messages; the cost is a larger message where consecutive messages repeat.

## Proxies and captures

- `chrome-websocket.txt` (headless Chrome 158 through HAProxy 3.5.0, 2026-12-03, asserted in `test/websocket/test_websocket_captures.rb`): HAProxy sends `:method: CONNECT`, `:scheme: https` on a cleartext hop, `:authority`, `:path: /cable`, `:protocol: websocket`, `sec-websocket-version: 13`, `sec-websocket-key`, `origin`, and `sec-websocket-extensions: permessage-deflate; client_max_window_bits`, with no `upgrade`, `connection` or `host` field. Chrome masks each frame, sends a 200000-byte text message as three fragments of 130984, 16 and 69000 bytes, sends an empty text message as a frame with no payload, and closes with the status code and the reason of the page (`1000`, `done`).
- Chrome fails a WebSocket whose answer selects none of the subprotocols the page offered: the first run of the capture page offered two subprotocols, the capture server selected none, and HAProxy ended the stream with no frame from Chrome.
- See `examples/haproxy.cfg`, `examples/nginx.conf`, and `examples/Caddyfile` for proxy configurations with WebSockets.

## Rules of RFC 6455 as written

| Rule id | Section | Condition | Close code |
|---|---|---|---|
| `WEBSOCKET-RSV` | RFC 6455 5.2 | RSV1, RSV2 or RSV3 is set. No extension is negotiated. | 1002 |
| `WEBSOCKET-OPCODE` | RFC 6455 5.2 | The opcode is 0x3 to 0x7 or 0xB to 0xF. | 1002 |
| `WEBSOCKET-MASK` | RFC 6455 5.1 | A frame of a client has no mask ("The server MUST close the connection upon receiving a frame that is not masked"). With `masked` false, a frame of a server has a mask. | 1002 |
| `WEBSOCKET-CONTROL-FRAGMENTED` | RFC 6455 5.5 | A Close, Ping or Pong frame has no FIN bit. | 1002 |
| `WEBSOCKET-CONTROL-LENGTH` | RFC 6455 5.5 | A control frame has a payload of more than 125 bytes. | 1002 |
| `WEBSOCKET-LENGTH` | RFC 6455 5.2 | A payload length below 126 is written in 2 bytes, a payload length below 65536 is written in 8 bytes, or the first bit of an 8-byte length is set ("the minimal number of bytes MUST be used to encode the length"). | 1002 |
| `WEBSOCKET-CONTINUATION` | RFC 6455 5.4 | A continuation frame arrives with no message in progress, or a text or binary frame arrives inside a fragmented message. | 1002 |
| `WEBSOCKET-CLOSE` | RFC 6455 5.5.1, 7.4.1, 7.4.2 | A Close frame has a body of 1 byte, or a status code that an endpoint does not send: below 1000, 1004, 1005, 1006, 1015, 1016 to 2999, or above 4999. | 1002 |
| `WEBSOCKET-UTF8` | RFC 6455 5.6, 8.1, 5.5.1 | A text message or the reason of a Close frame is not UTF-8. | 1007 |

Control frames between the fragments of a message are returned as their own events (RFC 6455 5.5: "Control frames can be interjected in the middle of a fragmented message"). A Close frame with no body is valid and gives the status code 1005 to the caller, which RFC 6455 7.4.1 designates for that case. A Close frame with a body of 1 byte is `WEBSOCKET-CLOSE`. Tana does not send 1005, 1006 or 1015 in a Close frame: `Tana::WebSocket.append_close` writes a Close frame with no body for 1005.

## Narrower than RFC 6455

| Rule id | Section narrowed | Condition | Close code |
|---|---|---|---|
| `WEBSOCKET-MESSAGE-LENGTH` | RFC 6455 10.4 | A message, with its fragments together, is longer than the limit of the decoder (1048576 bytes by default). The check is made on the frame header, before the payload arrives. Control frames do not count. | 1009 |

The limit is on the message: the payload lengths of the fragments are summed, and a fragment whose header takes the sum over the limit is refused at that header. 1048576 bytes is provisional and equal to the body buffer limit of the server.

## Choices

- A text message is checked as UTF-8 at its final frame, with the fragments joined. RFC 6455 5.6 says "a particular text frame might include a partial UTF-8 sequence; however, the whole message MUST contain valid UTF-8". A fragmented message that is not UTF-8 is refused at its end and not at the first bad fragment.
- Status codes 1012, 1013 and 1014 are accepted in a Close frame. RFC 6455 7.4.1 defines 1000 to 1011 and 1015, and 7.4.2 reserves 1000 to 2999 for the protocol; the three are later IANA registrations (Service Restart, Try Again Later, Bad Gateway), named by the design review and not read from the registry.
- `Tana::WebSocket.append_close` cuts a reason at 123 bytes, so the body fits a control frame. The cut can fall inside a character.
- Masking is a loop of `getbyte` and `setbyte`. `ruby -Ilib bench/mask.rb` on arm64 macOS (2026-12-03, AC power): 29 MB per second on Ruby 4.0.10, 133 to 136 MB per second with YJIT, and 496 to 515 MB per second in the Spinel build, the same for payloads of 125 bytes, 16 KB and 1 MiB. A form that reads 4 bytes with `unpack1("L<", offset:)` and writes 4 bytes with `setbyte` measured 94 to 97 MB per second with YJIT and 30 without, so the byte loop stays. A 64-bit form allocates an Integer per step for a value above the fixnum range. `IO::Buffer#xor!`, which boxcar uses, prints "IO::Buffer is experimental" under `ruby -w` on Ruby 4.0.10.
- `Tana::WebSocket.append_masked` is the client form, for the test client. A server sends frames with no mask (RFC 6455 5.1).

## Unverified

- `enqueue` with permessage-deflate from 8 threads is tested (`test_enqueue_from_several_threads_with_deflate`): each message inflates to what one thread sent. On CRuby the test also passes with the frame built outside the write mutex, so the test does not show that the mutex is needed there.

- Firefox and Safari WebSocket frames were not captured, and no capture has Chrome's Ping or Pong use or a Close that the browser starts on navigation.
- The registrations of 1012, 1013 and 1014, against the IANA WebSocket Close Code Number Registry.
- Open: the compression ratio and the speed of permessage-deflate under CRuby and Spinel, and a measurement for the threshold of 64 bytes.
- Firefox and Safari offers of `sec-websocket-extensions` were not captured. From memory and not checked: Safari offers `permessage-deflate` with no parameter, or the older `x-webkit-deflate-frame`.
- The message size limit has no measurement behind it.
- The Autobahn test suite was not run. Its fuzzing client is usually run from a container image (`crossbario/autobahn-testsuite`) or installed as the Python 2 package `autobahntestsuite`; this machine has no docker, podman or `wstest`, and nothing was installed.
- Whether a newer nginx has extended CONNECT to an upstream. The nginx documentation was not read; the statement above is the behavior of 1.31.10.

## Outbound validation and close

`write` and `enqueue` check UTF-8 before framing text. Invalid text and close reasons raise `WEBSOCKET-UTF8`. Invalid status codes raise `WEBSOCKET-CLOSE`. Close reasons are shortened to at most 123 bytes at a UTF-8 character boundary. A Ping after the local Close is ignored while waiting for the peer to close.

A single enqueued frame can exceed the pending byte budget and trigger `SLOW-CONSUMER`. For large messages, `write` and `write_binary` wait for space. The inflater resets after a final DEFLATE block (RFC 7692 section 7.2.3.4).
