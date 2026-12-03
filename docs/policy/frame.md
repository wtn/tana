# Frame policy

`Tana::HTTP2::Frame` validates stateless HTTP/2 frame rules (stream id scope, frame lengths, padding, and `SETTINGS` values) against RFC 9113 and RFC 9218, raising `Tana::Error` with the rule ids below. Stateful sequencing and flow-control rules belong to `Tana::HTTP2::Connection` ([connection.md](connection.md)).

## Rules of RFC 9113 and RFC 9218 as written

| Rule id | Section | Condition | Response |
|---|---|---|---|
| `FRAME-SIZE-LIMIT` | RFC 9113 4.2 | Frame length exceeds `SETTINGS_MAX_FRAME_SIZE`. | connection error, `FRAME_SIZE_ERROR` |
| `FRAME-SHORT` | RFC 9113 4.2 | Frame is shorter than its fixed fields (`Pad Length`, `HEADERS` priority fields, or `Promised Stream ID`) plus padding. | connection error, `FRAME_SIZE_ERROR` |
| `FRAME-STREAM-ZERO` | RFC 9113 6.1–6.4, 6.6, 6.10 | `DATA`, `HEADERS`, `PRIORITY`, `RST_STREAM`, `PUSH_PROMISE`, or `CONTINUATION` uses stream id `0`. | connection error, `PROTOCOL_ERROR` |
| `FRAME-STREAM-NONZERO` | RFC 9113 6.5, 6.7, 6.8 | `SETTINGS`, `PING`, or `GOAWAY` uses a non-zero stream id. | connection error, `PROTOCOL_ERROR` |
| `FRAME-PADDING` | RFC 9113 6.1, 6.2, 6.6 | `Pad Length` is greater than or equal to payload length. | connection error, `PROTOCOL_ERROR` |
| `FRAME-PRIORITY-SIZE` | RFC 9113 6.3 | `PRIORITY` length is not `5`. | stream error, `FRAME_SIZE_ERROR` |
| `FRAME-RST-STREAM-SIZE` | RFC 9113 6.4 | `RST_STREAM` length is not `4`. | connection error, `FRAME_SIZE_ERROR` |
| `FRAME-SETTINGS-SIZE` | RFC 9113 6.5 | `SETTINGS` length is not a multiple of `6`. | connection error, `FRAME_SIZE_ERROR` |
| `FRAME-SETTINGS-ACK-SIZE` | RFC 9113 6.5 | `SETTINGS` with `ACK` has a non-empty payload. | connection error, `FRAME_SIZE_ERROR` |
| `FRAME-PING-SIZE` | RFC 9113 6.7 | `PING` length is not `8`. | connection error, `FRAME_SIZE_ERROR` |
| `FRAME-GOAWAY-SIZE` | RFC 9113 4.2 | `GOAWAY` length is under `8`. | connection error, `FRAME_SIZE_ERROR` |
| `FRAME-WINDOW-UPDATE-SIZE` | RFC 9113 6.9 | `WINDOW_UPDATE` length is not `4`. | connection error, `FRAME_SIZE_ERROR` |
| `FRAME-WINDOW-UPDATE-ZERO` | RFC 9113 6.9 | `WINDOW_UPDATE` increment is `0`. | stream error, `PROTOCOL_ERROR` (connection error on stream `0`) |
| `SETTINGS-ENABLE-PUSH` | RFC 9113 6.5.2 | `SETTINGS_ENABLE_PUSH` is not `0` or `1` (`Tana::Client` also rejects `1` from a server). | connection error, `PROTOCOL_ERROR` |
| `SETTINGS-INITIAL-WINDOW-SIZE` | RFC 9113 6.5.2 | `SETTINGS_INITIAL_WINDOW_SIZE` exceeds `2**31 - 1`. | connection error, `FLOW_CONTROL_ERROR` |
| `SETTINGS-MAX-FRAME-SIZE` | RFC 9113 6.5.2 | `SETTINGS_MAX_FRAME_SIZE` is outside `2**14..(2**24 - 1)`. | connection error, `PROTOCOL_ERROR` |
| `SETTINGS-NO-RFC7540-PRIORITIES` | RFC 9218 2.1 | `SETTINGS_NO_RFC7540_PRIORITIES` is not `0` or `1`. | connection error, `PROTOCOL_ERROR` |

Unknown frame types (outside open header blocks), the reserved stream-id bit, and unknown `SETTINGS` identifiers are ignored (RFC 9113 4.1, 5.5, and 6.5.2).

## Choices within RFC 9113

* `FRAME-SIZE-LIMIT` and `FRAME-SHORT` trigger connection errors across all frame types.
* `Pad Length >= length` raises `FRAME-PADDING` (`PROTOCOL_ERROR`), whereas padding that crowds out `HEADERS` priority or `PUSH_PROMISE` fixed fields raises `FRAME-SHORT` (`FRAME_SIZE_ERROR`), following RFC 9113 text rather than RFC 7540's single `PROTOCOL_ERROR`.
* Self-dependent streams pass `Frame.check` because RFC 9113 5.3.2 removed RFC 7540 priority trees (`Frame.dependency` still exposes the field).
* `Frame.check_setting` accepts any value for `SETTINGS_ENABLE_CONNECT_PROTOCOL` because RFC 8441 section 3 defines no receiver error.

## Captures and h2spec

All captured `DATA`, `HEADERS`, `SETTINGS`, `WINDOW_UPDATE`, and `CONTINUATION` frames in `test/captures/` pass `Frame.check`, and `h2spec` 2.6 passes every frame and padding test against the cleartext listener (see [connection.md](connection.md) for the two RFC 7540 priority cases). Because captures lack `PADDED`, `PRIORITY`, `RST_STREAM`, `PING`, and `GOAWAY` frames, those paths are verified via unit tests and `h2spec`.
