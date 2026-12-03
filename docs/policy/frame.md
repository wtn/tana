# Frame policy

This document covers the rules of `Tana::HTTP2::Frame`, compared against RFC 9113 and RFC 9218. When `Tana::HTTP2::Frame` raises a `Tana::Error`, it carries one of the rule ids below. Because HTTP/2 framing is governed by RFC 9113 alone, no client standards are cited here.

`Tana::HTTP2::Frame` validates rules that apply to individual frames in either direction: stream id validity, frame lengths per type, padding, and setting values. Stateful connection and stream rules (frame ordering, `CONTINUATION` sequences, client `PUSH_PROMISE`, and flow-control windows) belong to `Tana::HTTP2::Connection` (`docs/policy/connection.md`).

## Rules of RFC 9113 as written

| Rule id | RFC 9113 | Condition | Response |
|---|---|---|---|
| `FRAME-SIZE-LIMIT` | 4.2 | The frame length exceeds `SETTINGS_MAX_FRAME_SIZE`. | connection error, `FRAME_SIZE_ERROR` |
| `FRAME-SHORT` | 4.2 | The frame is shorter than its fixed fields (`Pad Length`, `HEADERS` priority fields, or `Promised Stream ID`) plus its padding. | connection error, `FRAME_SIZE_ERROR` |
| `FRAME-STREAM-ZERO` | 6.1, 6.2, 6.3, 6.4, 6.6, 6.10 | A `DATA`, `HEADERS`, `PRIORITY`, `RST_STREAM`, `PUSH_PROMISE`, or `CONTINUATION` frame uses stream id 0. | connection error, `PROTOCOL_ERROR` |
| `FRAME-STREAM-NONZERO` | 6.5, 6.7, 6.8 | A `SETTINGS`, `PING`, or `GOAWAY` frame uses a non-zero stream id. | connection error, `PROTOCOL_ERROR` |
| `FRAME-PADDING` | 6.1, 6.2, 6.6 | `Pad Length` is greater than or equal to the frame payload length. | connection error, `PROTOCOL_ERROR` |
| `FRAME-PRIORITY-SIZE` | 6.3 | A `PRIORITY` frame length is not 5. | stream error, `FRAME_SIZE_ERROR` |
| `FRAME-RST-STREAM-SIZE` | 6.4 | A `RST_STREAM` frame length is not 4. | connection error, `FRAME_SIZE_ERROR` |
| `FRAME-SETTINGS-SIZE` | 6.5 | A `SETTINGS` frame length is not a multiple of 6. | connection error, `FRAME_SIZE_ERROR` |
| `FRAME-SETTINGS-ACK-SIZE` | 6.5 | A `SETTINGS` frame with the `ACK` flag has a non-empty payload. | connection error, `FRAME_SIZE_ERROR` |
| `FRAME-PING-SIZE` | 6.7 | A `PING` frame length is not 8. | connection error, `FRAME_SIZE_ERROR` |
| `FRAME-GOAWAY-SIZE` | 4.2 | A `GOAWAY` frame length is less than 8. | connection error, `FRAME_SIZE_ERROR` |
| `FRAME-WINDOW-UPDATE-SIZE` | 6.9 | A `WINDOW_UPDATE` frame length is not 4. | connection error, `FRAME_SIZE_ERROR` |
| `FRAME-WINDOW-UPDATE-ZERO` | 6.9 | A `WINDOW_UPDATE` frame carries an increment of 0. | stream error, `PROTOCOL_ERROR` (or connection error on stream 0) |
| `SETTINGS-ENABLE-PUSH` | 6.5.2 | `SETTINGS_ENABLE_PUSH` is neither 0 nor 1. | connection error, `PROTOCOL_ERROR` |
| `SETTINGS-INITIAL-WINDOW-SIZE` | 6.5.2 | `SETTINGS_INITIAL_WINDOW_SIZE` exceeds `2**31 - 1`. | connection error, `FLOW_CONTROL_ERROR` |
| `SETTINGS-MAX-FRAME-SIZE` | 6.5.2 | `SETTINGS_MAX_FRAME_SIZE` is outside `2**14` to `2**24 - 1`. | connection error, `PROTOCOL_ERROR` |
| `SETTINGS-NO-RFC7540-PRIORITIES` | RFC 9218 2.1 | `SETTINGS_NO_RFC7540_PRIORITIES` is neither 0 nor 1. | connection error, `PROTOCOL_ERROR` |

Frames with types not defined in RFC 9113 pass `Tana::HTTP2::Frame.check`, since unknown frame types must be ignored (RFC 9113 4.1 and 5.5). The reserved bit in the stream id is ignored (RFC 9113 4.1), and unknown setting identifiers pass `Tana::HTTP2::Frame.check_setting` (RFC 9113 6.5.2).

## Choices within RFC 9113

* `FRAME-SIZE-LIMIT` and `FRAME-SHORT` are treated as connection errors for every frame type. RFC 9113 4.2 requires a connection error for frames carrying a field block, `SETTINGS` frames, and stream 0 frames, while leaving `DATA` frames open.
* `FRAME-PADDING` and `FRAME-SHORT` separate padding errors according to RFC 9113 wording. A `Pad Length` greater than or equal to the frame length raises `FRAME-PADDING`, while a smaller `Pad Length` that leaves no room for the fixed fields of `HEADERS` or `PUSH_PROMISE` raises `FRAME-SHORT`. RFC 7540 treated both as `PROTOCOL_ERROR`, which is what h2spec expects.
* `FRAME-WINDOW-UPDATE-ZERO` uses a single rule id for both stream and connection errors; the caller determines the scope from the stream id.
* `Tana::HTTP2::Frame.check` does not reject self-dependent streams. RFC 9113 5.3.2 dropped the RFC 7540 priority scheme, so that rule exists only in RFC 7540 5.3.1. `Tana::HTTP2::Frame.dependency` exposes the stream dependency if a caller needs it.
* `Tana::HTTP2::Frame.check_setting` accepts any value for `SETTINGS_ENABLE_CONNECT_PROTOCOL`. RFC 8441 section 3 states the value is 0 or 1, but does not define a receiver error.

`Tana::Client` rejects `SETTINGS_ENABLE_PUSH = 1` from a server with `SETTINGS-ENABLE-PUSH` (RFC 9113 6.5.2).

## Rules left to `Tana::HTTP2::Connection`

* Rejecting unknown frame types that appear inside a header block (RFC 9113 5.5).
* Handling changes to `SETTINGS_NO_RFC7540_PRIORITIES` after the initial `SETTINGS` frame, which RFC 9218 2.1 allows a receiver to treat as a connection error.

## Captures

The capture files in `test/captures/` (recorded with curl 8, HAProxy 3, and nginx 1.31) contain `DATA`, `HEADERS`, `SETTINGS`, `WINDOW_UPDATE`, and `CONTINUATION` frames. Every captured frame passes `Tana::HTTP2::Frame.check` and every captured setting passes `Tana::HTTP2::Frame.check_setting`. Because none of the captured `HEADERS` frames carry `PADDED` or `PRIORITY` flags, and no `PRIORITY`, `RST_STREAM`, `PING`, or `GOAWAY` frames appear in the captures, the rules for those cases rely on RFC 9113 and unit tests.

## h2spec

h2spec 2.6 passes all frame test cases against the cleartext listener, including the `HEADERS` padding cases. The two failing h2spec cases are documented in `docs/policy/connection.md`.
