# Connection policy

The rules of `Tana::HTTP2::Connection` for the state of the connection and of its streams. The rule id is in `event_rule` of the `EVENT_CLOSE`, `EVENT_RESET` or `EVENT_REFUSED` event. The rules of single frames are in `policy/frame.md`, of HPACK in `policy/hpack.md`, and of request fields in `policy/request_fields.md`. A rule id that starts with `HPACK-` is a connection error of type COMPRESSION_ERROR, except `HPACK-LIST-SIZE`.

## Rules of RFC 9113

| Rule id | RFC 9113 | Condition | Response |
|---|---|---|---|
| `CONNECTION-PREFACE` | 3.4 | The client preface is wrong, or the first frame is not a SETTINGS frame. | connection error, PROTOCOL_ERROR |
| `CONNECTION-FIELD-BLOCK` | 4.3, 5.5 | A frame other than CONTINUATION on the same stream arrives inside a field block. | connection error, PROTOCOL_ERROR |
| `CONNECTION-CONTINUATION` | 6.10 | CONTINUATION with no field block in progress. | connection error, PROTOCOL_ERROR |
| `CONNECTION-PUSH-PROMISE` | 8.4 | PUSH_PROMISE from a client. | connection error, PROTOCOL_ERROR |
| `STREAM-ID` | 5.1.1 | HEADERS on an even stream id, or on an unused id below the last stream id. | connection error, PROTOCOL_ERROR |
| `STREAM-IDLE` | 5.1 | DATA, RST_STREAM or WINDOW_UPDATE on an idle stream. | connection error, PROTOCOL_ERROR |
| `STREAM-CLOSED` | 5.1 | DATA or HEADERS after END_STREAM on an open stream; DATA on a closed stream; HEADERS on a stream the peer reset. | stream error, STREAM_CLOSED |
| `STREAM-CLOSED` | 5.1 | HEADERS on a stream that both sides closed. | connection error, STREAM_CLOSED |
| `FLOW-CONNECTION-WINDOW` | 6.9.1 | DATA passes the connection window. | connection error, FLOW_CONTROL_ERROR |
| `FLOW-STREAM-WINDOW` | 6.9.1 | DATA passes the stream window. | stream error, FLOW_CONTROL_ERROR |
| `FLOW-WINDOW-OVERFLOW` | 6.9.1, 6.9.2 | A send window passes 2**31-1. | stream error for a stream WINDOW_UPDATE, else connection error, FLOW_CONTROL_ERROR |
| `REQUEST-TRAILERS-OPEN` | 8.1 | A second HEADERS on a stream without END_STREAM. | stream error, PROTOCOL_ERROR |
| `HPACK-LIST-SIZE` | 10.5.1 | The header list is above SETTINGS_MAX_HEADER_LIST_SIZE. | `:status 431` with the rule id for a request head; stream error, PROTOCOL_ERROR for trailers |
| `LIMIT-CONCURRENT-STREAMS` | 5.1.2 | A request above SETTINGS_MAX_CONCURRENT_STREAMS. | stream error, REFUSED_STREAM |
| `TIMEOUT-SETTINGS-ACK` | 6.5.3 | No SETTINGS acknowledgement within `settings_timeout`. | connection error, SETTINGS_TIMEOUT |

Frames on a stream that Tana reset, or on a stream above the last stream id of the final GOAWAY, are ignored, and DATA on such a stream returns to the connection window (RFC 9113 5.1 and 6.8). The memory of closed streams has 256 entries. PRIORITY frames are checked for length and ignored, and Tana sends SETTINGS_NO_RFC7540_PRIORITIES 1 (RFC 9218 2.1).

During shutdown, the final GOAWAY fixes the upper bound on the last stream id. A subsequent connection error cannot raise the bound. A malformed PRIORITY frame on an idle stream causes a connection error. When the initial stream window is below 65,535 bytes, Tana applies the reduction to open streams when the peer acknowledges SETTINGS.

The server retains input for pending stream events until dispatch, including DATA and trailers arriving after the response has ended. A reset stream occupies a reactor handler slot until its handler returns. Tunnel writes use the configured write deadline.

## Limits of Tana

Each limit counts in a period of 10 seconds and ends the connection with ENHANCE_YOUR_CALM (RFC 9113 10.5 permits the connection error). The defaults are provisional: no load measurement backs the numbers.

| Rule id | Default | Counts | Attack class |
|---|---|---|---|
| `LIMIT-RESETS` | 500 | RST_STREAM frames from the peer | rapid reset |
| `LIMIT-REFUSALS` | 100 | stream errors and refused requests that the peer caused | resets sent by the server for malformed frames |
| `LIMIT-SETTINGS` | 100 | SETTINGS frames | SETTINGS flood |
| `LIMIT-PINGS` | 100 | PING frames | PING flood |
| `LIMIT-EMPTY-FRAMES` | 100 | DATA frames with no content and no END_STREAM | empty frame flood |
| `LIMIT-CONTINUATION-FRAMES` | 16 per field block | CONTINUATION frames | CONTINUATION flood |
| `LIMIT-FIELD-BLOCK` | SETTINGS_MAX_HEADER_LIST_SIZE | the encoded bytes of a field block | CONTINUATION flood |
| `TIMEOUT-HEADERS` | 10 seconds | the time from HEADERS to the end of the field block | slow field block |

HPACK memory is bounded by the table size of 4096 and by the header list size (`policy/hpack.md`).

## Other choices

- `REQUEST-TRAILERS-TUNNEL`: HEADERS on an extended CONNECT stream after the request head is a stream error of type PROTOCOL_ERROR.
- A zero-length DATA frame with END_STREAM on a stream with unsent window is written as it is.
- The debug data of a GOAWAY for a connection error is the message of the error.

## h2spec

h2spec 2.6.0 runs against the cleartext listener in `test/integration/test_h2spec.rb`: 146 cases, 144 pass. The 2 cases that fail follow RFC 7540 where RFC 9113 has no rule:

| h2spec case | h2spec expects | Tana | Reason |
|---|---|---|---|
| http2/5.3.1, 1: HEADERS frame that depends on itself | stream error, PROTOCOL_ERROR | the request is served | RFC 9113 5.3.2 leaves out the priority scheme, and the rule is in RFC 7540 5.3.1 alone. Tana sends SETTINGS_NO_RFC7540_PRIORITIES 1. |
| http2/5.3.1, 2: PRIORITY frame that depends on itself | stream error, PROTOCOL_ERROR | the frame is ignored | the same |

The cases for HEADERS padding pass. The cases for malformed requests pass with the `:status 400` response before the RST_STREAM.

## Server behavior on top of the engine

`Tana::Server::Session` adds these rules. The capture and proxy versions are HAProxy 3.5.0 and nginx 1.31.10.

- The server writes its SETTINGS frame after the first bytes of the client, and gives a connection that starts with an HTTP/1.x request line to the HTTP/1.1 handling of `policy/http1.md`. A client that sends nothing gets no frame before the close at `preface_timeout`. RFC 9113 3.4: "The server connection preface consists of a potentially empty SETTINGS frame (Section 6.5) that MUST be the first frame the server sends in the HTTP/2 connection." The section sets no time for the frame (read 2026-12-04).
- A request is given to the app at the end of the request, or when its body passes `body_buffer_limit`. Body bytes within the limit are returned to the flow-control windows on arrival, and bytes past the limit as the app reads them.
- After the app returns, a stream whose request is unfinished is reset with NO_ERROR (RFC 9113 8.1).
- An error from the app is a 500 while the response head is unsent, and RST_STREAM with INTERNAL_ERROR after the response head.
- A request that finds `max_threads` app threads busy waits in a queue of `max_queue` requests for up to `queue_timeout` seconds. A request that finds the queue full, or waits past the timeout, is reset with REFUSED_STREAM.
- `STREAM-CANCELLED`: a read or a write of the app on a stream that the peer reset, or on a connection that is closed, raises a `Tana::Error` with this rule. The server ends the request with no further response and does not report the error to the error hook. `Tana::Testing::Transport` raises the same rule after `cancel`.
- `TIMEOUT-WRITE`: a write that gets no send window within `write_timeout` resets the stream with CANCEL.
- A malformed `Forwarded` or `X-Forwarded-For` field from a trusted proxy is answered with a 400 (`policy/forwarded.md`).
- The health path is answered on the reader thread with 200, or with 503 while the server shuts down or a request has run for longer than `stuck_after` seconds. HAProxy 3.5.0 checks the path over HTTP/2 in `test/integration/test_server_proxies.rb`.
- Timeouts, each with a counter: `preface_timeout` (GOAWAY and close), `idle_timeout` on a connection with no open stream (final GOAWAY and close), `ping_interval` and `ping_timeout` on a connection with an open stream and no input (PING, then GOAWAY and close), and the body rate. A request body below `min_body_rate` over `body_rate_period` is answered with 408 before the app runs, and reset with CANCEL after the app started. A request whose app has unread chunks is not checked. The engine has the SETTINGS acknowledgement and field block deadlines.
- A drain sends the first GOAWAY, waits `goaway_delay`, closes the listeners, sends the final GOAWAY, and closes each connection when its requests end or after `drain_timeout` (RFC 9113 6.8).
- The holder of the write lock of a connection is the one thread that writes the socket. An app thread or the reader thread that left output in the engine takes the lock when the lock is free, takes the output and does one write that does not block. The writer thread writes the remainder with blocking writes. A thread that finds the lock taken wakes the writer thread.
- After a connection error the server sends the GOAWAY, closes its sending side and reads up to `linger_timeout` for the peer to close.

## Latency and the reading role

See `bench/latency.rb` and `bench/throughput.rb` for latency and throughput measurements, and `lib/tana/cli/command.rb` for `RUBY_THREAD_TIMESLICE` and thread priority defaults.

## Unverified


- Each limit is to be compared with the description of its CVE. The table has no CVE number until that check is done.
- The WINDOW_UPDATE batching (half of the window) against the upload patterns in `nginx-upload.txt` and `haproxy-upload.txt`.
