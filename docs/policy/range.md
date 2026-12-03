# Range policy

`Tana::FieldValue::Range` parses `Range` request headers against RFC 9110 and WHATWG Fetch. `parse` returns `BYTES` for a valid single byte range, `IGNORED` when the server should return a full `200` representation, or raises `Tana::Error` with one of the rule ids below.

Applications invoke this parser directly with `request["range"]` (or through `send_file` and `--public`). Unhandled `Tana::Error` exceptions increment `rejected.input` and return `400` with the rule id (or `RST_STREAM` with `INTERNAL_ERROR` after the response head).

## What clients send

WHATWG Fetch serializes single byte ranges (`bytes=0-` or `bytes=0-499`), which captures across Chrome 158–159, Firefox 161–162, Safari 27, curl 8, ffmpeg/ffprobe 9, Node 26, HAProxy 3, and nginx 1.31 confirm (`test/test_form_captures.rb` and `test_media_requests_of_browsers`):

* **Media playback:** Chrome, Firefox, and `ffmpeg` use open-ended ranges (`bytes=0-`, `bytes=N-`) without `If-Range`, while Safari probes `bytes=0-1` followed by closed full-file and 64 KiB block ranges. No browser media request used multiple ranges, suffix ranges, or spaces.
* **Resumed downloads:** Chrome and Safari send `bytes=N-` with `If-Range` set to the response ETag, whereas Firefox retries with `bytes=N-` and no `If-Range`.
* **Proxies and CLI:** HAProxy and uncached nginx forward `Range` and `If-Range` verbatim. curl `-r 0-0,-1` sends `bytes=0-0,-1` (returned as `IGNORED`).

## Rules, ignored values, and narrowings

| Rule id / Result | Section | Condition | Outcome |
|---|---|---|---|
| `RANGE-SYNTAX` | RFC 9110 14.1–14.2 | Missing `unit=range-set`; invalid `bytes` spec (`first-pos "-" [ last-pos ]` or `"-" suffix-length`); invalid token bytes in unknown units; empty list elements (`bytes=0-1,,2-3`); or whitespace anywhere except around list commas (rejects `bytes= 0-1`). | 400 |
| `RANGE-INVALID` | RFC 9110 14.1.1 | `last-pos < first-pos`. | 400 |
| `RANGE-LENGTH` | Tana limit | Header exceeds 256 bytes (provisional). | 400 |
| `RANGE-POSITION` | Narrower than RFC 9110 14.1.1 | Offset has more than 18 significant digits (fits signed 64-bit integers). | 400 |
| `IGNORED` | RFC 9110 14.2, 17.15 | Unknown unit (`items=0-5`) or syntactically valid multi-range request (`bytes=0-0,-1`, avoiding `multipart/byteranges` amplification). | Full `200` response |

## Satisfiability and `If-Range`

`satisfiable?(size)`, `offset(size)`, and `length(size)` implement RFC 9110 14.1.2: integer ranges require `first-pos < size` (clamping `last-pos` to `size - 1`), and suffix ranges require `suffix-length > 0` (clamping to `size`). `send_file` handles `If-Range` separately, honoring ranges only when `If-Range` is absent or matches a strong ETag and otherwise returning `200` (`test_byte_ranges_if_range_and_416`).

## Unverified

* Safari dropped-media retries, PDF viewer multi-range behavior, nginx `proxy_cache`/`slice` range rewriting, and whether any real client emits `bytes= 0-1` with a leading space remain unverified.
