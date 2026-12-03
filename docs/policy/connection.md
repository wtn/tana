# Connection policy

`Tana::HTTP2::Connection` enforces HTTP/2 connection and stream state rules, recording the triggering rule id on `EVENT_CLOSE`, `EVENT_RESET`, or `EVENT_REFUSED`. Frame-level rules live in [frame.md](frame.md), HPACK rules in [hpack.md](hpack.md), and request header rules in [request_fields.md](request_fields.md). Every `HPACK-` error triggers a connection-level `COMPRESSION_ERROR` except `HPACK-LIST-SIZE`.

## Rules of RFC 9113

| Rule id | RFC 9113 | Condition | Response |
|---|---|---|---|
| `CONNECTION-PREFACE` | 3.4 | Invalid client preface, or the first frame is not `SETTINGS`. | connection error, `PROTOCOL_ERROR` |
| `CONNECTION-FIELD-BLOCK` | 4.3, 5.5 | A frame other than `CONTINUATION` on the same stream arrives during an open field block. | connection error, `PROTOCOL_ERROR` |
| `CONNECTION-CONTINUATION` | 6.10 | `CONTINUATION` arrives with no field block in progress. | connection error, `PROTOCOL_ERROR` |
| `CONNECTION-PUSH-PROMISE` | 8.4 | The client sends `PUSH_PROMISE`. | connection error, `PROTOCOL_ERROR` |
| `STREAM-ID` | 5.1.1 | `HEADERS` uses an even stream id or an unused id below the last stream id. | connection error, `PROTOCOL_ERROR` |
| `STREAM-IDLE` | 5.1 | `DATA`, `RST_STREAM`, or `WINDOW_UPDATE` arrives on an idle stream. | connection error, `PROTOCOL_ERROR` |
| `STREAM-CLOSED` | 5.1 | `DATA` or `HEADERS` arrives after `END_STREAM`, `DATA` arrives on a closed stream, or `HEADERS` arrives on a peer-reset stream. | stream error, `STREAM_CLOSED` |
| `STREAM-CLOSED` | 5.1 | `HEADERS` arrives on a stream closed by both sides. | connection error, `STREAM_CLOSED` |
| `FLOW-CONNECTION-WINDOW` | 6.9.1 | `DATA` exceeds the connection receive window. | connection error, `FLOW_CONTROL_ERROR` |
| `FLOW-STREAM-WINDOW` | 6.9.1 | `DATA` exceeds the stream receive window. | stream error, `FLOW_CONTROL_ERROR` |
| `FLOW-WINDOW-OVERFLOW` | 6.9.1, 6.9.2 | A send window exceeds `2**31 - 1`. | stream error for stream `WINDOW_UPDATE`, else connection error (`FLOW_CONTROL_ERROR`) |
| `REQUEST-TRAILERS-OPEN` | 8.1 | A second `HEADERS` frame lacks `END_STREAM`. | stream error, `PROTOCOL_ERROR` |
| `HPACK-LIST-SIZE` | 10.5.1 | Decoded header list exceeds `SETTINGS_MAX_HEADER_LIST_SIZE`. | `:status 431` with rule id for request heads; stream error (`PROTOCOL_ERROR`) for trailers |
| `LIMIT-CONCURRENT-STREAMS` | 5.1.2 | New request exceeds `SETTINGS_MAX_CONCURRENT_STREAMS`. | stream error, `REFUSED_STREAM` |
| `TIMEOUT-SETTINGS-ACK` | 6.5.3 | No `SETTINGS` ACK arrives within `settings_timeout`. | connection error, `SETTINGS_TIMEOUT` |

Frames on streams already reset by Tana (up to 256 remembered closed streams) or above the final `GOAWAY` stream id are ignored, and their `DATA` bytes are credited back to the connection receive window (RFC 9113 5.1 and 6.8). Valid `PRIORITY` frames are ignored after length checks, and Tana sends `SETTINGS_NO_RFC7540_PRIORITIES = 1` (RFC 9218 2.1). Malformed `PRIORITY` frames on idle streams remain connection errors.

During shutdown, the final `GOAWAY` freezes the last stream id ceiling. Initial stream window reductions below 65,535 bytes apply to open streams once the peer acknowledges `SETTINGS`. Pending stream input is retained until dispatch, and on the reactor a reset stream holds its handler slot until the handler returns.

## Limits of Tana

Rate limits count events over a 10-second rolling window (`LIMIT_PERIOD`) and close offending connections with `ENHANCE_YOUR_CALM` (RFC 9113 10.5). Default thresholds are provisional. On connections from a `--trust-proxy` peer multiplexing many users, `LIMIT-RESETS`, `LIMIT-REFUSALS`, `LIMIT-PINGS`, and `LIMIT-WINDOW-UPDATES` are multiplied by 20, and `LIMIT-REFUSED-HEADERS` is disabled.

| Rule id | Default | Counts | CVE / Advisory |
|---|---|---|---|
| `LIMIT-RESETS` | 500 / 10 s | Peer `RST_STREAM` frames on open or closed streams. | CVE-2019-9514, CVE-2023-44487 (Rapid Reset) |
| `LIMIT-REFUSED-HEADERS` | 1 MiB / 10 s | Decoded header bytes rejected by header budgets (`max(connection_header_budget, max_header_list_size)`). | See [resource limits](../reference/configuration.md#resource-limits) |
| `LIMIT-REFUSALS` | 100 / 10 s | Server `RST_STREAM` errors (`fail_stream`), `refuse` calls, and post-reset frames (excluding in-flight frames within the receive window plus one `END_STREAM`; early `413` refusals use a separate 500 / 10 s cap). | CVE-2019-9514, CVE-2025-8671 / VU#767506 (MadeYouReset) |
| `LIMIT-SETTINGS` | 100 / 10 s; 64 entries/frame (`MAX_SETTINGS_PER_FRAME`) | Non-ACK `SETTINGS` frames and per-frame parameter count. | CVE-2019-9515 (Settings Flood) |
| `LIMIT-PINGS` | 100 / 10 s | Non-ACK `PING` frames, minus one per `RST_STREAM` on an open stream. | CVE-2019-9512 (Ping Flood) |
| `LIMIT-EMPTY-FRAMES` | 100 / 10 s | `DATA` frames with 0 content bytes (including padded) and no `END_STREAM`. | CVE-2019-9518 (Empty Frames Flood) |
| `LIMIT-WINDOW-UPDATES` | 500 / 10 s | `WINDOW_UPDATE` increments under 1,024 bytes (`SMALL_WINDOW_UPDATE`), minus two per server-sent `DATA` frame. | CVE-2019-9511 (Data Dribble), CVE-2026-49975 (HTTP/2 Bomb) |
| `LIMIT-CONTINUATION-FRAMES` | 16 / block | `CONTINUATION` frames in one header block. | VU#421644 (CONTINUATION Flood: CVE-2024-27316, CVE-2024-28182, CVE-2024-27983, CVE-2024-24549) |
| `LIMIT-FIELD-BLOCK` | `SETTINGS_MAX_HEADER_LIST_SIZE` (65,536 B) | Pre-decode encoded bytes in one field block. | VU#421644 (CONTINUATION Flood) |
| `TIMEOUT-HEADERS` | 10 s | Elapsed time from `HEADERS` to `END_HEADERS`. | VU#421644 (slow CONTINUATION) |
| `HPACK-LIST-OVERFLOW` | `2 * SETTINGS_MAX_HEADER_LIST_SIZE` | Post-overflow literal-with-indexing copies in one field block. | CVE-2016-1544, CVE-2016-6581, CVE-2026-49975 (HPACK / HTTP/2 Bomb) |

HPACK memory is bounded by a 4,096-byte dynamic table (`MAX_SIZE_UPDATES = 2`), `HPACK-LIST-SIZE` (counting 32 bytes of overhead per entry), and flat integer-span storage ([hpack.md](hpack.md)).

### HTTP/2 CVE cross-check

| CVE / Advisory | Attack mechanics | Tana defense | Executable test | Notes / gaps |
|---|---|---|---|---|
| CVE-2016-1544, CVE-2016-6581 (HPACK Bomb) | Repeated references to dynamic-table entries amplify decoded memory. | 4 KiB dynamic table, 32-byte overhead in `HPACK-LIST-SIZE` (64 KiB), zero-copy skip past overflow, and `HPACK-LIST-OVERFLOW` (`2x`). | `test_a_header_block_of_indexed_references_to_a_large_entry`, `test_hpack_literal_indexing_bomb_and_closed_reset_rate_limit` | Flat `HPACK::Block` spans prevent object amplification. |
| CVE-2019-9511 (Data Dribble) | Tiny flow-control increments force tiny outbound writes. | `LIMIT-WINDOW-UPDATES` (500 increments < 1,024 B / 10 s) and `OutputBudget` credit-based `write_timeout` (1 KiB restores 1 s). | `test_http2_settings_entry_cap_and_window_update_coalescing_and_rate_limit`, `test_small_window_updates_do_not_extend_the_write_timeout_indefinitely` | Enforced in both threaded and reactor modes. |
| CVE-2019-9512 (Ping Flood) | Non-ACK `PING` flood queues unbounded `PING ACK` replies. | `LIMIT-PINGS` (100 / 10 s) sends `GOAWAY` (`ENHANCE_YOUR_CALM`). | `test_ping_and_settings_floods` | Peer `PING ACK` frames generate no reply and are uncounted. |
| CVE-2019-9513 (Resource Loop) | Cyclic `PRIORITY` updates spike priority-tree CPU. | No RFC 7540 priority tree; `PRIORITY` frames are ignored and `SETTINGS_NO_RFC7540_PRIORITIES = 1` is sent. | `test_priority_and_unknown_frames_are_ignored`, `test_malformed_priority_on_idle_stream` | Immune by design. |
| CVE-2019-9514 (Reset Flood) | Malformed streams force unbounded server `RST_STREAM` writes. | `LIMIT-RESETS` (500 / 10 s) and `LIMIT-REFUSALS` (100 / 10 s). | `test_rapid_reset`, `test_stream_errors_caused_by_the_peer_are_limited` | Thresholds are provisional. |
| CVE-2019-9515 (Settings Flood) | `SETTINGS` floods burn CPU and queue ACKs. | `LIMIT-SETTINGS` (100 / 10 s) and `MAX_SETTINGS_PER_FRAME = 64`. | `test_ping_and_settings_floods`, `test_http2_settings_entry_cap_and_window_update_coalescing_and_rate_limit` | `SETTINGS ACK` frames are ignored. |
| CVE-2019-9516 (0-Length Headers Leak) | Empty header names leak per-header state or memory. | `REQUEST-FIELD-NAME` rejects empty names (`400` + `PROTOCOL_ERROR`), counted in `LIMIT-REFUSALS`, freeing flat spans. | `test_field_names` (`test/http2/test_request_fields.rb`) | Also covered by `test_malformed_requests`. |
| CVE-2019-9517 (Internal Data Buffering) | Zero peer receive windows pin unbounded outbound data. | `send_data` respects `min(stream_window, conn_window, peer_max_frame_size)`, `OutputBudget` enforces `TIMEOUT-WRITE` (`CANCEL`), and waiting bytes count against `max_buffered_response_bytes`. | `test_throttled_large_download_stays_bounded`, `test_small_window_updates_do_not_extend_the_write_timeout_indefinitely` | Writers receive backpressure while waiting on window credit. |
| CVE-2019-9518 (Empty Frames Flood) | Empty `DATA` or `CONTINUATION` frames burn CPU. | `LIMIT-EMPTY-FRAMES` (100 / 10 s on `content == 0`, catching padded frames) and `LIMIT-CONTINUATION-FRAMES` (16 / block). | `test_empty_data_frames`, `test_padded_empty_data_frames`, `test_continuation_limits` | Empty `HEADERS` fail `REQUEST-PSEUDO-MISSING` and count toward `LIMIT-REFUSALS`. |
| CVE-2023-44487 (Rapid Reset) | Rapid `HEADERS` + `RST_STREAM` bypasses `MAX_CONCURRENT_STREAMS`. | `LIMIT-RESETS` (500 / 10 s including closed streams), skipping app dispatch for cancelled queued requests, and `CLOSED_MEMORY = 256`. | `test_rapid_reset`, `test_the_reset_count_starts_again_after_the_period`, `test_hpack_literal_indexing_bomb_and_closed_reset_rate_limit`, `test_cancelled_queued_request_does_not_invoke_app` | Default threshold is provisional. |
| VU#421644 (CONTINUATION Flood: CVE-2024-27316, CVE-2024-28182, CVE-2024-27983, CVE-2024-24549) | Unterminated `CONTINUATION` sequences exhaust CPU and memory. | `LIMIT-CONTINUATION-FRAMES` (16), `LIMIT-FIELD-BLOCK` (64 KiB pre-decode), and `TIMEOUT-HEADERS` (10 s) send `ENHANCE_YOUR_CALM`. | `test_continuation_limits`, `test_header_completion_deadline` | Enforced before HPACK decode and stream creation. |
| CVE-2025-8671 / VU#767506 (MadeYouReset: CVE-2025-48989, CVE-2025-55163) | Valid `HEADERS` followed by stream errors force server `RST_STREAM` frames. | `LIMIT-REFUSALS` (100 / 10 s) counts `fail_stream`, `refuse`, and frames on `CLOSED_SENT_RESET`; per-connection thread (`max_threads - 1`) and reactor slot caps bound work. | `test_madeyoureset_stream_errors_are_limited`, `test_stream_errors_caused_by_the_peer_are_limited`, `test_http2_early_refusal_flood_closes_connection` | In-flight handlers still unwind cooperatively on next I/O or return. |
| CVE-2026-49975 (HTTP/2 Bomb) | Combines HPACK amplification with zero-window stalling to pin memory. | `HPACK-LIST-SIZE`, `HPACK-LIST-OVERFLOW`, flat spans, `LIMIT-WINDOW-UPDATES`, `OutputBudget`, `max_buffered_header_bytes`, `max_running_header_bytes`, and `max_buffered_body_bytes`. | `test_a_header_block_of_indexed_references_to_a_large_entry`, `test_hpack_literal_indexing_bomb_and_closed_reset_rate_limit`, `test_small_window_updates_do_not_extend_the_write_timeout_indefinitely`, `test_body_buffer_budget_is_shared_and_released` | Combined HPACK + zero-window multi-minute soak test remains a future addition. |

## Floods over a socket

`test/server/test_http2_floods.rb` runs socket-level floods against both threaded and reactor modes: unterminated `CONTINUATION` (empty, 1-byte, and full), `SETTINGS`, `PING`, empty `DATA`, 1-byte `WINDOW_UPDATE`, large dynamic-table references, table refills, oversized table updates, and 16 concurrent 1 MiB zero-window streams. Each flood terminates with `GOAWAY` (`ENHANCE_YOUR_CALM`, or `COMPRESSION_ERROR` for oversized table updates) within 3 seconds, or cancels zero-window streams at `write_timeout`, staying within 262,144 server bytes written, 2 CPU seconds, and 16 MiB retained memory before serving a fresh `200` request. The suite also sends 200,000 ignored `PRIORITY` and unknown frames on one connection and verifies that a subsequent request still succeeds.

## Other choices

* `REQUEST-TRAILERS-TUNNEL`: a second `HEADERS` frame on an extended `CONNECT` stream triggers a stream error (`PROTOCOL_ERROR`).
* Zero-length `DATA` frames carrying `END_STREAM` are sent immediately even when the send window is `0`.
* Error `GOAWAY` frames include the rule id in debug data.

## h2spec

In `test/integration/test_h2spec.rb` (`h2spec` 2.6), 144 of 146 cases pass. The two failures test RFC 7540 priority rules removed in RFC 9113 5.3.2 (Tana sends `SETTINGS_NO_RFC7540_PRIORITIES = 1`):

| h2spec case | h2spec expects | Tana |
|---|---|---|
| `http2/5.3.1`, case 1: self-dependent `HEADERS` | stream error, `PROTOCOL_ERROR` | Serves the request |
| `http2/5.3.1`, case 2: self-dependent `PRIORITY` | stream error, `PROTOCOL_ERROR` | Ignores the frame |

## Server behavior on top of the engine

`Tana::Server::Session` (verified with HAProxy 3 and nginx 1.31) adds:

* **First-byte routing:** Tana waits for client bytes before sending `SETTINGS` so HTTP/1.x request lines can route to HTTP/1.1 ([http1.md](http1.md)). Silent connections close at `preface_timeout` without receiving frames (permitted by RFC 9113 3.4).
* **Request body buffering:** By default, bodies up to `body_buffer_limit` buffer in memory (`max_buffered_body_bytes`) and larger uploads spool to unlinked temporary files (`max_spooled_body_bytes`) before taking an app thread. With `stream_request_bodies = true` (or `body_buffer_limit = 0`), Tana dispatches once bytes pass `body_buffer_limit` and replenishes receive windows as the app reads.
* **Early return and errors:** Returning before reading the full request resets the stream with `NO_ERROR` (RFC 9113 8.1). Unhandled exceptions return `500` before the response head, or `RST_STREAM` (`INTERNAL_ERROR`) afterwards. Malformed trusted proxy headers return `400` ([forwarded.md](forwarded.md)).
* **Queueing and cancellation:** When all `max_threads` are busy, up to `max_queue` streams wait for `queue_timeout` before receiving `REFUSED_STREAM`. Reading or writing on a peer-reset stream raises `Tana::Error` (`STREAM-CANCELLED`) and exits quietly without firing the error hook. Exhausting `write_timeout` (including deferred responses and `limit.output_wait` preemptions) resets the stream with `CANCEL` (`TIMEOUT-WRITE`).
* **Health checks:** Answered on the reader thread with `200`, or `503` while draining or when a running request makes no I/O progress for `stuck_after` seconds.
* **Timeouts:** Independent timers track `preface_timeout`, `idle_timeout`, `ping_interval` + `ping_timeout` on active streams, `min_body_rate` over `body_rate_period` (suspended while unread chunks wait after dispatch), `body_timeout` (sending `408` before dispatch or `CANCEL` after), `TIMEOUT-HEADERS`, and `TIMEOUT-SETTINGS-ACK` (restarted while streams upload).
* **Shutdown and write serialization:** Graceful drain sends an initial `GOAWAY`, waits `goaway_delay`, closes listeners, sends the final `GOAWAY`, and waits up to `drain_timeout` (RFC 9113 6.8). Connection errors send `GOAWAY`, half-close writes, and discard input for `linger_timeout`. Outbound frames try one non-blocking write under the connection write mutex when uncontended and otherwise wake the writer thread.

## Upload flow control

`test/http2/test_upload_windows.rb` replays `DATA` frame sizes from 16 nginx and 8 HAProxy upload captures, verifying stream and connection `WINDOW_UPDATE` increments at the half-window mark and confirming that stream cancellation returns unread bytes to the connection window.
