# Connection policy

This document covers the rules of `Tana::HTTP2::Connection` for connection and stream state. When an error occurs, the rule id appears in `event_rule` on `EVENT_CLOSE`, `EVENT_RESET`, or `EVENT_REFUSED`. Individual frame rules live in `docs/policy/frame.md`, HPACK rules in `docs/policy/hpack.md`, and request field rules in `docs/policy/request_fields.md`. Any rule id starting with `HPACK-` triggers a connection error of type `COMPRESSION_ERROR`, with the sole exception of `HPACK-LIST-SIZE`.

## Rules of RFC 9113

| Rule id | RFC 9113 | Condition | Response |
|---|---|---|---|
| `CONNECTION-PREFACE` | 3.4 | The client preface is invalid, or the first frame is not a `SETTINGS` frame. | connection error, `PROTOCOL_ERROR` |
| `CONNECTION-FIELD-BLOCK` | 4.3, 5.5 | A frame other than `CONTINUATION` on the same stream arrives inside an open field block. | connection error, `PROTOCOL_ERROR` |
| `CONNECTION-CONTINUATION` | 6.10 | A `CONTINUATION` frame arrives with no field block in progress. | connection error, `PROTOCOL_ERROR` |
| `CONNECTION-PUSH-PROMISE` | 8.4 | The client sends a `PUSH_PROMISE` frame. | connection error, `PROTOCOL_ERROR` |
| `STREAM-ID` | 5.1.1 | `HEADERS` arrives on an even stream id, or on an unused stream id lower than the last stream id. | connection error, `PROTOCOL_ERROR` |
| `STREAM-IDLE` | 5.1 | `DATA`, `RST_STREAM`, or `WINDOW_UPDATE` arrives on an idle stream. | connection error, `PROTOCOL_ERROR` |
| `STREAM-CLOSED` | 5.1 | `DATA` or `HEADERS` arrives after `END_STREAM` on an open stream, `DATA` arrives on a closed stream, or `HEADERS` arrives on a stream the peer reset. | stream error, `STREAM_CLOSED` |
| `STREAM-CLOSED` | 5.1 | `HEADERS` arrives on a stream closed by both sides. | connection error, `STREAM_CLOSED` |
| `FLOW-CONNECTION-WINDOW` | 6.9.1 | `DATA` exceeds the connection receive window. | connection error, `FLOW_CONTROL_ERROR` |
| `FLOW-STREAM-WINDOW` | 6.9.1 | `DATA` exceeds the stream receive window. | stream error, `FLOW_CONTROL_ERROR` |
| `FLOW-WINDOW-OVERFLOW` | 6.9.1, 6.9.2 | A send window exceeds `2**31 - 1`. | stream error for a stream `WINDOW_UPDATE`, otherwise connection error (`FLOW_CONTROL_ERROR`) |
| `REQUEST-TRAILERS-OPEN` | 8.1 | A second `HEADERS` frame arrives on a stream without `END_STREAM`. | stream error, `PROTOCOL_ERROR` |
| `HPACK-LIST-SIZE` | 10.5.1 | The decoded header list exceeds `SETTINGS_MAX_HEADER_LIST_SIZE`. | `:status 431` with the rule id for a request head; stream error (`PROTOCOL_ERROR`) for trailers |
| `LIMIT-CONCURRENT-STREAMS` | 5.1.2 | A new request exceeds `SETTINGS_MAX_CONCURRENT_STREAMS`. | stream error, `REFUSED_STREAM` |
| `TIMEOUT-SETTINGS-ACK` | 6.5.3 | No `SETTINGS` acknowledgement arrives within `settings_timeout`. | connection error, `SETTINGS_TIMEOUT` |

Frames arriving on a stream that Tana already reset, or on a stream above the last stream id of the final `GOAWAY`, are ignored, and any `DATA` on those streams is returned to the connection receive window (RFC 9113 5.1 and 6.8). Tana remembers the last 256 closed streams. `PRIORITY` frames are checked for length and otherwise ignored, and Tana advertises `SETTINGS_NO_RFC7540_PRIORITIES = 1` (RFC 9218 2.1).

During shutdown, the final `GOAWAY` fixes the upper bound on the last stream id, so a later connection error cannot raise it. A malformed `PRIORITY` frame on an idle stream triggers a connection error. When Tana configures an initial stream window below 65,535 bytes, the reduction is applied to already-open streams once the peer acknowledges `SETTINGS`.

The server retains incoming input for pending stream events until dispatch, including `DATA` and trailers arriving after a response has ended. On the reactor, a reset stream continues to occupy a handler slot until its handler returns. Tunnel writes respect the configured write deadline.

## Limits of Tana

Rate limits count events over a 10-second window (`LIMIT_PERIOD`) and terminate offending connections with `ENHANCE_YOUR_CALM` (permitted by RFC 9113 10.5). These default thresholds are provisional and are not backed by production load measurements. On a connection from a trusted proxy (`--trust-proxy`), which carries many users, `LIMIT-RESETS`, `LIMIT-REFUSALS`, `LIMIT-PINGS` and `LIMIT-WINDOW-UPDATES` are 20 times as high and `LIMIT-REFUSED-HEADERS` does not apply. Set `--trust-proxy` for a proxy that shares its upstream connections between users.

| Rule id | Default | Counts | CVE / Advisory |
|---|---|---|---|
| `LIMIT-RESETS` | 500 / 10 s | Peer `RST_STREAM` frames (on open or closed streams) | CVE-2019-9514, CVE-2023-44487 (Rapid Reset) |
| `LIMIT-REFUSED-HEADERS` | 1 MiB / 10 s by default | Decoded list bytes rejected by the header budgets. The limit is the larger of `connection_header_budget` and `max_header_list_size`. | See [resource limits](../reference/configuration.md#resource-limits) |
| `LIMIT-REFUSALS` | 100 / 10 s | Server-sent `RST_STREAM` errors (`fail_stream`), refused requests (`refuse`), and frames on server-reset streams. Uploads answered early with 413 count toward a separate limit of 500 / 10 s. Frames that were in flight when the server reset the stream, up to the receive window and one `END_STREAM`, do not count. | CVE-2019-9514, CVE-2025-8671 / VU#767506 (MadeYouReset) |
| `LIMIT-SETTINGS` | 100 / 10 s; 64 entries/frame (`MAX_SETTINGS_PER_FRAME`) | Non-ACK `SETTINGS` frames and per-frame parameter count | CVE-2019-9515 (Settings Flood) |
| `LIMIT-PINGS` | 100 / 10 s | Non-ACK `PING` frames, less one for each `RST_STREAM` on an open stream (some proxies send a `PING` with each reset) | CVE-2019-9512 (Ping Flood) |
| `LIMIT-EMPTY-FRAMES` | 100 / 10 s | `DATA` frames with 0 content bytes (including padded frames) and no `END_STREAM` | CVE-2019-9518 (Empty Frames Flood) |
| `LIMIT-WINDOW-UPDATES` | 500 / 10 s | `WINDOW_UPDATE` frames with an increment below 1,024 bytes (`SMALL_WINDOW_UPDATE`), less two for each `DATA` frame that the server sent | CVE-2019-9511 (Data Dribble), CVE-2026-49975 (HTTP/2 Bomb) |
| `LIMIT-CONTINUATION-FRAMES` | 16 per field block | `CONTINUATION` frames in a single header block | VU#421644 (CONTINUATION Flood: CVE-2024-27316, CVE-2024-28182, CVE-2024-27983, CVE-2024-24549) |
| `LIMIT-FIELD-BLOCK` | `SETTINGS_MAX_HEADER_LIST_SIZE` (65,536 bytes) | Encoded bytes of a field block before HPACK decoding | VU#421644 (CONTINUATION Flood) |
| `TIMEOUT-HEADERS` | 10 seconds | Elapsed time from `HEADERS` to `END_HEADERS` | VU#421644 (slow CONTINUATION / field block) |
| `HPACK-LIST-OVERFLOW` | `2 * SETTINGS_MAX_HEADER_LIST_SIZE` | Post-overflow literal-with-indexing copies in a single field block | CVE-2016-1544, CVE-2016-6581, CVE-2026-49975 (HPACK / HTTP/2 Bomb) |

HPACK memory is bounded by a 4,096-byte dynamic table (`MAX_SIZE_UPDATES = 2`), the uncompressed header list size with 32 bytes of per-entry overhead (`HPACK-LIST-SIZE`), and flat integer-span storage (`docs/policy/hpack.md`).

### HTTP/2 CVE cross-check

| CVE / Advisory | Attack mechanics | Tana defense | Executable test | Notes / gaps |
|---|---|---|---|---|
| CVE-2016-1544, CVE-2016-6581 (HPACK Bomb) | Small dynamic-table entries referenced repeatedly to expand memory on decode. | 4 KiB dynamic table, 32-byte RFC 7541 overhead counted in `HPACK-LIST-SIZE` (64 KiB), zero-copy skip after overflow, and `HPACK-LIST-OVERFLOW` copy cap (`2x`). | `test_a_header_block_of_indexed_references_to_a_large_entry`, `test_hpack_literal_indexing_bomb_and_closed_reset_rate_limit` | Flat `HPACK::Block` spans avoid per-field object amplification. |
| CVE-2019-9511 (Data Dribble) | Tiny flow-control windows and small `WINDOW_UPDATE` frames stall outbound writes in tiny chunks. | `LIMIT-WINDOW-UPDATES` (500 increments < 1,024 B / 10 s) plus `OutputBudget` credit-based `write_timeout` (1 KiB restores 1 s) in both threaded and reactor servers. | `test_http2_settings_entry_cap_and_window_update_coalescing_and_rate_limit`, `test_small_window_updates_do_not_extend_the_write_timeout_indefinitely` | Enforced on both threaded and reactor HTTP/2 paths. |
| CVE-2019-9512 (Ping Flood) | Non-ACK `PING` flood forces unbounded `PING ACK` queuing. | `LIMIT-PINGS` (100 non-ACK `PING` / 10 s) closes the connection with `ENHANCE_YOUR_CALM`. | `test_ping_and_settings_floods` | Peer `PING ACK` frames generate no reply and do not count toward `LIMIT-PINGS`. |
| CVE-2019-9513 (Resource Loop) | Cyclic or churning `PRIORITY` updates spike priority-tree CPU. | No RFC 7540 priority tree is maintained; valid `PRIORITY` frames are ignored after length checks, and `SETTINGS_NO_RFC7540_PRIORITIES = 1` is sent. | `test_priority_and_unknown_frames_are_ignored`, `test_malformed_priority_on_idle_stream` | Immune by design. |
| CVE-2019-9514 (Reset Flood) | Malformed streams or rapid resets force unbounded server `RST_STREAM` queuing. | `LIMIT-RESETS` (500 / 10 s) and `LIMIT-REFUSALS` (100 / 10 s). | `test_rapid_reset`, `test_stream_errors_caused_by_the_peer_are_limited` | Thresholds are provisional. |
| CVE-2019-9515 (Settings Flood) | Flood of `SETTINGS` frames or oversized setting lists burns CPU and queues ACKs. | `LIMIT-SETTINGS` (100 non-ACK frames / 10 s) and `MAX_SETTINGS_PER_FRAME = 64`. | `test_ping_and_settings_floods`, `test_http2_settings_entry_cap_and_window_update_coalescing_and_rate_limit` | `SETTINGS ACK` frames generate no reply and are ignored. |
| CVE-2019-9516 (0-Length Headers Leak) | Zero-length header names leak per-header state or memory. | `REQUEST-FIELD-NAME` rejects empty names (`400` + `PROTOCOL_ERROR`), counted in `LIMIT-REFUSALS`; flat block spans are freed on refusal. | `test_field_names` (`test/http2/test_request_fields.rb`) | Also covered by `test_malformed_requests`. |
| CVE-2019-9517 (Internal Data Buffering) | Zero or tiny peer receive windows force unbounded outbound buffering. | `send_data` respects `min(stream_window, conn_window, peer_max_frame_size)`; writers block and time out via `OutputBudget` (`TIMEOUT-WRITE` -> `CANCEL`). Waiting output is charged to `max_buffered_response_bytes` with a share per client address. | `test_throttled_large_download_stays_bounded`, `test_small_window_updates_do_not_extend_the_write_timeout_indefinitely` | Application threads or fibers receive backpressure while waiting on the window. |
| CVE-2019-9518 (Empty Frames Flood) | Endless empty `DATA` (without `END_STREAM`) or empty `CONTINUATION` frames burn CPU. | `LIMIT-EMPTY-FRAMES` (100 / 10 s, inspecting `content == 0` so padded empty `DATA` is caught) and `LIMIT-CONTINUATION-FRAMES` (16 / block). | `test_empty_data_frames`, `test_padded_empty_data_frames`, `test_continuation_limits` | Empty `HEADERS` blocks fail `REQUEST-PSEUDO-MISSING` and count toward `LIMIT-REFUSALS`. |
| CVE-2023-44487 (Rapid Reset) | Opening streams and immediately sending `RST_STREAM` bypasses `MAX_CONCURRENT_STREAMS`. | `LIMIT-RESETS` (500 / 10 s, including closed streams); cancelled queued requests skip app dispatch; `CLOSED_MEMORY = 256` bounds state tracking. | `test_rapid_reset`, `test_the_reset_count_starts_again_after_the_period`, `test_hpack_literal_indexing_bomb_and_closed_reset_rate_limit`, `test_cancelled_queued_request_does_not_invoke_app` | Default `reset_limit = 500` per 10 s is provisional and unbenchmarked under real traffic. |
| VU#421644 (CONTINUATION Flood: CVE-2024-27316, CVE-2024-28182, CVE-2024-27983, CVE-2024-24549) | Unterminated `CONTINUATION` frames exhaust memory and CPU without `END_HEADERS`. | `LIMIT-CONTINUATION-FRAMES` (16), `LIMIT-FIELD-BLOCK` (64 KiB pre-decode cap), and `TIMEOUT-HEADERS` (10 s) all close the connection with `ENHANCE_YOUR_CALM`. | `test_continuation_limits`, `test_header_completion_deadline` | Caps apply before HPACK decoding and stream creation. |
| CVE-2025-8671 / VU#767506 (MadeYouReset: CVE-2025-48989, CVE-2025-55163) | Valid `HEADERS` followed by stream-scoped errors tricks the server into sending `RST_STREAM`, bypassing `MAX_CONCURRENT_STREAMS` and client reset counters. | `LIMIT-REFUSALS` (100 / 10 s) counts every server-sent `fail_stream`, `refuse`, and follow-up frame on `CLOSED_SENT_RESET`; the threaded server caps running plus queued streams per connection (`max_threads - 1`) and the reactor holds the handler slot until it returns. | `test_madeyoureset_stream_errors_are_limited`, `test_stream_errors_caused_by_the_peer_are_limited`, `test_http2_early_refusal_flood_closes_connection` | Cancelling in-flight app handlers still depends on cooperative I/O or return; per-connection worker and slot caps bound backend work. |
| CVE-2026-49975 (HTTP/2 Bomb) | Chains HPACK amplification with zero-window or tiny `WINDOW_UPDATE` stalling to pin memory. | `HPACK-LIST-SIZE` (32-byte per-entry overhead), `HPACK-LIST-OVERFLOW`, flat `HPACK::Block` spans, `LIMIT-WINDOW-UPDATES`, `OutputBudget`, `max_buffered_header_bytes`, `max_running_header_bytes` (headers of running requests, also after a reset) and `max_buffered_body_bytes` (256 MiB). | `test_a_header_block_of_indexed_references_to_a_large_entry`, `test_hpack_literal_indexing_bomb_and_closed_reset_rate_limit`, `test_small_window_updates_do_not_extend_the_write_timeout_indefinitely`, `test_body_buffer_budget_is_shared_and_released` | A combined HPACK plus zero-window soak test would be a useful addition for sustained soak benchmarks. |

## Floods over a socket

`test/server/test_http2_floods.rb` exercises each flood over a UNIX socket against both the threaded server and the reactor: unterminated `CONTINUATION` floods (empty, single-byte, and full frames), `SETTINGS`, `PING`, empty `DATA`, single-byte `WINDOW_UPDATE`, header blocks referencing a single large table entry, dynamic table refills, an oversized table size update, and a zero receive window across 16 concurrent 1 MiB streams. Each flood ends in `GOAWAY` with `ENHANCE_YOUR_CALM` (or `COMPRESSION_ERROR` for the oversized table size update) and closes within 3 seconds, or terminates each zero-window stream after `write_timeout` without sending `DATA`.

The flood suite bounds bytes written by the server (262,144 bytes), process CPU time (2 seconds), and retained memory after the flood (16 MiB), and verifies that a fresh connection still receives a 200 afterwards. After sending `GOAWAY`, the server reads and discards peer input for up to `linger_timeout` (1 second) before closing. `PRIORITY` frames and unknown frame types are not rate-limited: the test drops 200,000 of them and verifies that the connection still serves a subsequent request.

## Other choices

* `REQUEST-TRAILERS-TUNNEL`: a `HEADERS` frame arriving on an extended `CONNECT` stream after the initial request head triggers a stream error (`PROTOCOL_ERROR`).
* A zero-length `DATA` frame with `END_STREAM` on a stream without available send window is still written immediately.
* When closing a connection on an error, the `GOAWAY` debug data carries the error message.

## h2spec

h2spec 2.6 runs against the cleartext listener in `test/integration/test_h2spec.rb`: 144 of 146 cases pass. The two failing cases enforce RFC 7540 rules that RFC 9113 dropped:

| h2spec case | h2spec expects | Tana | Reason |
|---|---|---|---|
| `http2/5.3.1`, case 1: `HEADERS` frame depending on itself | stream error, `PROTOCOL_ERROR` | serves the request | RFC 9113 5.3.2 removed the priority scheme, so this rule exists only in RFC 7540 5.3.1. Tana sends `SETTINGS_NO_RFC7540_PRIORITIES = 1`. |
| `http2/5.3.1`, case 2: `PRIORITY` frame depending on itself | stream error, `PROTOCOL_ERROR` | ignores the frame | Same reason. |

All `HEADERS` padding cases pass, and malformed-request cases pass by sending `:status 400` before `RST_STREAM`.

## Server behavior on top of the engine

`Tana::Server::Session` adds the following behavior (verified with HAProxy 3 and nginx 1.31):

* The server waits for the client's first bytes before writing its `SETTINGS` frame, allowing connections starting with an HTTP/1.x request line to be routed to HTTP/1.1 handling (`docs/policy/http1.md`). A client that sends nothing receives no frame before being closed at `preface_timeout`. RFC 9113 3.4 requires the server's `SETTINGS` frame to be the first frame sent, without specifying when it must be written.
* By default, a request is dispatched to the application once its full body arrives: bytes within `body_buffer_limit` stay in memory (charged to `max_buffered_body_bytes` and `max_buffered_body_bytes_per_address`), and larger bodies spool to an unlinked temporary file (charged to `max_spooled_body_bytes` and `max_spooled_body_bytes_per_address`) before taking an app thread. Setting `stream_request_bodies = true` (or `body_buffer_limit = 0`) dispatches once body bytes pass `body_buffer_limit`, crediting bytes beyond the limit back to flow-control windows as the application reads them.
* If the application returns before the request stream finishes, the server resets the stream with `NO_ERROR` (RFC 9113 8.1).
* Unhandled application exceptions return 500 if the response head has not been sent yet, or reset the stream with `INTERNAL_ERROR` afterwards.
* When all `max_threads` worker threads are busy, incoming requests wait in a queue of size `max_queue` for up to `queue_timeout` seconds. Requests that find the queue full or expire while waiting are reset with `REFUSED_STREAM`.
* `STREAM-CANCELLED`: reading or writing on a stream reset by the peer (or on a closed connection) raises `Tana::Error` with this rule id. The server ends the request quietly without reporting the error to the error hook. `Tana::Testing::Transport` raises the same rule after `cancel`.
* `TIMEOUT-WRITE`: a write that receives no send window within `write_timeout` resets the stream with `CANCEL`. The limit also covers a complete response that left its app thread (`response.deferred`), and the server raises the same rule in an app thread that gives way to queued requests (`limit.output_wait`).
* Malformed `Forwarded` or `X-Forwarded-For` headers from a trusted proxy receive 400 (`docs/policy/forwarded.md`).
* The health check path is answered directly on the reader thread with 200, or with 503 while shutting down or whenever a request has made no progress for `stuck_after` seconds. Response bytes that the client took and request body chunks that the app received are progress. `test/integration/test_server_proxies.rb` tests HAProxy active health checks over HTTP/2.
* Each timeout maintains its own counter: `preface_timeout` (`GOAWAY` and close), `idle_timeout` when no streams are open (final `GOAWAY` and close), `ping_interval` and `ping_timeout` when a stream is open with no peer input (`PING`, then `GOAWAY` and close), and request body checks (`timeout.body`). A request body arriving slower than `min_body_rate` over `body_rate_period` receives 408 before dispatch, or `CANCEL` after the application has started (unread chunks after dispatch suspend the rate check). The independent `body_timeout` deadline applies until the end of the request body, including when the rate check is suspended. Expiry sends 408 before dispatch or resets a dispatched stream with `CANCEL`. The engine separately enforces `SETTINGS` acknowledgement and field-block deadlines. The acknowledgement deadline starts again while a stream is open, since the client can be blocked behind its own upload.
* During a graceful drain, the server sends an initial `GOAWAY`, waits `goaway_delay`, closes listening sockets, sends the final `GOAWAY`, and closes each connection once its streams finish or after `drain_timeout` (RFC 9113 6.8).
* Only the holder of a connection's write lock writes to the socket. When an application thread or the reader thread produces outbound frames and the lock is free, it takes the lock and performs a single non-blocking write; if output remains, or if the lock is already held, it wakes the writer thread to finish with blocking writes.
* After a connection error, the server sends `GOAWAY`, half-closes its write side, and reads for up to `linger_timeout` waiting for the peer to close.

## Latency and the reading role

See `bench/latency.rb` and `bench/throughput.rb` for latency and throughput benchmarks, and `lib/tana/cli/command.rb` for `RUBY_THREAD_TIMESLICE` and thread priority defaults.

## Upload flow control

`test/http2/test_upload_windows.rb` replays `DATA` frame sizes captured from 16 nginx uploads (including nginx's buffered upload path) and 8 HAProxy uploads. The test verifies the sequence and increments of stream and connection `WINDOW_UPDATE` frames as consumption crosses half of each receive window, and confirms that cancelling a stream returns its unread credit to the connection window so subsequent uploads can finish.
