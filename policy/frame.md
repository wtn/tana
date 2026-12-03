# Frame policy

The rules of `Tana::HTTP2::Frame`. A `Tana::Error` from `Tana::HTTP2::Frame` carries the rule id of one entry below. Framing follows RFC 9113 alone, so the entries cite RFC 9113 and no client standard.

`Tana::HTTP2::Frame` checks what holds for a frame in both directions: the stream id and the length for the frame type, the padding, and setting values. Rules that depend on the state of a stream or of the connection (the order of frames, CONTINUATION sequences, PUSH_PROMISE from a client, flow-control windows) belong to `Tana::HTTP2::Connection` at build step 2.

## Rules of RFC 9113 as written

| Rule id | RFC 9113 | Condition | Response |
|---|---|---|---|
| `FRAME-SIZE-LIMIT` | 4.2 | The frame length is above SETTINGS_MAX_FRAME_SIZE. | connection error, FRAME_SIZE_ERROR |
| `FRAME-SHORT` | 4.2 | The frame is shorter than its fixed fields (Pad Length, the priority fields of HEADERS, the Promised Stream ID) plus its padding. | connection error, FRAME_SIZE_ERROR |
| `FRAME-STREAM-ZERO` | 6.1, 6.2, 6.3, 6.4, 6.6, 6.10 | A DATA, HEADERS, PRIORITY, RST_STREAM, PUSH_PROMISE or CONTINUATION frame has stream id 0. | connection error, PROTOCOL_ERROR |
| `FRAME-STREAM-NONZERO` | 6.5, 6.7, 6.8 | A SETTINGS, PING or GOAWAY frame has a stream id other than 0. | connection error, PROTOCOL_ERROR |
| `FRAME-PADDING` | 6.1, 6.2, 6.6 | The Pad Length is the frame length or more. | connection error, PROTOCOL_ERROR |
| `FRAME-PRIORITY-SIZE` | 6.3 | A PRIORITY frame has a length other than 5. | stream error, FRAME_SIZE_ERROR |
| `FRAME-RST-STREAM-SIZE` | 6.4 | A RST_STREAM frame has a length other than 4. | connection error, FRAME_SIZE_ERROR |
| `FRAME-SETTINGS-SIZE` | 6.5 | A SETTINGS frame has a length that is not a multiple of 6. | connection error, FRAME_SIZE_ERROR |
| `FRAME-SETTINGS-ACK-SIZE` | 6.5 | A SETTINGS frame with the ACK flag has a payload. | connection error, FRAME_SIZE_ERROR |
| `FRAME-PING-SIZE` | 6.7 | A PING frame has a length other than 8. | connection error, FRAME_SIZE_ERROR |
| `FRAME-GOAWAY-SIZE` | 4.2 | A GOAWAY frame has a length below 8. | connection error, FRAME_SIZE_ERROR |
| `FRAME-WINDOW-UPDATE-SIZE` | 6.9 | A WINDOW_UPDATE frame has a length other than 4. | connection error, FRAME_SIZE_ERROR |
| `FRAME-WINDOW-UPDATE-ZERO` | 6.9 | A WINDOW_UPDATE frame has an increment of 0. | stream error, PROTOCOL_ERROR; connection error on stream 0 |
| `SETTINGS-ENABLE-PUSH` | 6.5.2 | SETTINGS_ENABLE_PUSH is neither 0 nor 1. | connection error, PROTOCOL_ERROR |
| `SETTINGS-INITIAL-WINDOW-SIZE` | 6.5.2 | SETTINGS_INITIAL_WINDOW_SIZE is above 2**31-1. | connection error, FLOW_CONTROL_ERROR |
| `SETTINGS-MAX-FRAME-SIZE` | 6.5.2 | SETTINGS_MAX_FRAME_SIZE is outside 2**14 to 2**24-1. | connection error, PROTOCOL_ERROR |
| `SETTINGS-NO-RFC7540-PRIORITIES` | RFC 9218 2.1 | SETTINGS_NO_RFC7540_PRIORITIES is neither 0 nor 1. | connection error, PROTOCOL_ERROR |

A frame of a type outside RFC 9113 passes `Tana::HTTP2::Frame.check` (RFC 9113 4.1 and 5.5: an unknown frame type is ignored). The reserved bit of the stream id is ignored (RFC 9113 4.1). A setting with an unknown id passes `Tana::HTTP2::Frame.check_setting` (RFC 9113 6.5.2).

The entries were compared with the text of RFC 9113 and RFC 9218 on 2026-12-03.

## Choices within RFC 9113

- `FRAME-SIZE-LIMIT` and `FRAME-SHORT` are connection errors for each frame type. RFC 9113 4.2 requires a connection error for a frame that carries a field block, a SETTINGS frame and a frame on stream 0, and leaves a DATA frame open.
- `FRAME-PADDING` and `FRAME-SHORT` split the padding cases as RFC 9113 words them. A Pad Length of the frame length or more is `FRAME-PADDING`. A smaller Pad Length that leaves a HEADERS or PUSH_PROMISE frame without room for its fixed fields is `FRAME-SHORT`. RFC 7540 made both cases a PROTOCOL_ERROR, and h2spec follows RFC 7540.
- `FRAME-WINDOW-UPDATE-ZERO` is one rule id for both scopes. The caller reads the scope from the stream id.
- `Tana::HTTP2::Frame.check` has no rule for a stream that depends on itself. RFC 9113 5.3.2 leaves out the priority scheme, and the rule exists in RFC 7540 5.3.1 alone. `Tana::HTTP2::Frame.dependency` returns the stream dependency for a caller that wants the RFC 7540 rule.
- `Tana::HTTP2::Frame.check_setting` passes each value of SETTINGS_ENABLE_CONNECT_PROTOCOL. RFC 8441 section 3 says the value is 0 or 1 and gives the receiver no error.

## Rules left to `Tana::HTTP2::Connection`

- A client that receives SETTINGS_ENABLE_PUSH 1 (RFC 9113 6.5.2), which concerns the test client.
- A frame of an unknown type inside a field block (RFC 9113 5.5).
- A change of SETTINGS_NO_RFC7540_PRIORITIES after the first SETTINGS frame, which a receiver may treat as a connection error (RFC 9218 2.1).

## Captures

The capture files in `test/captures/` (curl 8.7.1, HAProxy 3.5.0, nginx 1.31.10, recorded on 2026-12-03) contain DATA, HEADERS, SETTINGS, WINDOW_UPDATE and CONTINUATION frames. Each frame passes `Tana::HTTP2::Frame.check`, and each setting passes `Tana::HTTP2::Frame.check_setting`. No HEADERS frame in the files has the PADDED or PRIORITY flag, and the files have no PRIORITY, RST_STREAM, PING or GOAWAY frame, so the rules for those frames rest on RFC 9113 and the unit tests.

## h2spec

h2spec 2.6.0 passes its frame cases against the cleartext listener, the HEADERS padding cases included. The two cases that fail are recorded in `policy/connection.md`.
