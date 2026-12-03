# Range policy

This document covers the rules of `Tana::FieldValue::Range`, compared against RFC 9110 and WHATWG Fetch. When `parse` raises a `Tana::Error`, it carries one of the rule ids listed below.

`parse` returns `BYTES` for a valid single byte range and `IGNORED` for values the server should treat as absent (resulting in a normal 200 response with the full representation). Tana's server code does not invoke this parser automatically; applications create a parser and pass `request["range"]`. If the application does not rescue a `Tana::Error` from this parser, `Tana::Server::Session` responds with `:status 400`, `content-type: text/plain`, and the rule id as the body (when the response head has not been sent yet). If the response head has already been sent, the server sends `RST_STREAM` with `INTERNAL_ERROR`. Each such rejection increments `rejected.input` by 1.

## What browsers send

The "add a range header" algorithm in WHATWG Fetch writes `bytes=`, the starting offset, `-`, and optionally the ending offset (`bytes=0-` or `bytes=0-499`). The "parse a single range header value" algorithm also handles suffix ranges (`bytes=-500`) and notes that the single-range form is the most common form used by user agents for media playback and resumed downloads.

## Captures

Form and media captures were collected across Chrome (158–159), Firefox (161–162), Safari 27 (including Safari Technology Preview 27), curl 8, ffmpeg/ffprobe 9, Node 26 fetch, Python 3.15 urllib, Ruby `net/http`, HAProxy 3, and nginx 1.31. They are asserted in `test/test_form_captures.rb` and `test_media_requests_of_browsers`.

* During media playback and seeking (`video` and `audio` elements):
  * Chrome and Firefox send open-ended ranges (`bytes=0-` on load, and `bytes=N-` when seeking or fetching a trailer index at the end of an MP4 file). After a dropped connection, Firefox retries with `bytes=N-` and no `If-Range` header.
  * Safari sends an initial probe (`bytes=0-1`) followed by a closed range covering the entire file (`bytes=0-<last-byte>`). After a seek, Safari requests closed ranges in fixed-size blocks (64 KiB) and then requests up to whatever data it already has buffered.
  * None of the browser media requests contained multiple ranges, suffix ranges, spaces, or an `If-Range` header.
* ffmpeg and ffprobe send open-ended `bytes=N-` ranges for initial loads, seeks (`-ss`), end-of-file MP4 indices, and reconnects (`-reconnect 1`), without sending `If-Range`. Explicit offsets (`-offset` and `-end_offset`) produce closed ranges (`bytes=1000-1999`), and `-seekable 0` omits the `Range` header. Without `-reconnect`, ffmpeg reports a dropped response as an error and stops.
* For resumed downloads:
  * Safari sends `bytes=N-` along with `If-Range` set to the first response's ETag when resuming a dropped or paused download.
  * Chrome automatically resumes dropped downloads with `bytes=N-` and `If-Range` set to the ETag. Pausing and resuming manually in Chrome simply pauses reading on the existing connection and sends no new request.
  * Firefox sends `bytes=N-` without an `If-Range` header when retrying a dropped download or resuming a paused one. Cancelling and restarting sends a fresh request without `Range`.
* For curl and scripting clients:
  * curl sends `bytes=0-99` for `-r 0-99`, `bytes=-500` for `-r -500`, `bytes=100-` for `-C 100`, and `bytes=0-0,-1` for `-r 0-0,-1` (which `parse` marks as `IGNORED`). Using `-C -` on a partial file sends `bytes=N-` without `If-Range`; on an already-complete file, it sends `bytes=<size>-`, which is unsatisfiable (416). `--retry` after a dropped response retries without a `Range` header. curl passes `-r` arguments after `bytes=` verbatim (so `-r " 0-1"` produces `bytes= 0-1`).
  * Manually set `range` headers in Chrome/Node fetch and `Net::HTTP::Get#range=` in Ruby arrive as `bytes=0-99`.
* HAProxy and uncached nginx (`proxy_pass`) forward `Range` and `If-Range` unchanged, including multi-range values, spaces after `=`, non-byte units, inverted ranges, uppercase units (`BYTES=0-1`), and invalid syntax.

## Rules of RFC 9110 as written

| Rule id | Section | Condition | Response |
|---|---|---|---|
| `RANGE-SYNTAX` | RFC 9110 14.1, 14.1.1, 14.2 | The value does not match `range-unit "=" range-set`. For `bytes`, a range-spec is not `first-pos "-" [ last-pos ]` or `"-" suffix-length`. For other units, a range-spec contains a byte outside `0x21-0x2B` and `0x2D-0x7E`. | 400 |
| `RANGE-INVALID` | RFC 9110 14.1.1 | `last-pos` is less than `first-pos`. | 400 |

RFC 9110 14.2 allows a server to either ignore or reject an invalid `Range` header; Tana rejects it. The unit name `bytes` is compared case-insensitively (RFC 9110 14.1).

## Ignored values

| Value | Section | Behavior |
|---|---|---|
| Another range unit (`items=0-5`) | RFC 9110 14.2 ("An origin server MUST ignore a Range header field that contains a range unit it does not understand.") | `parse` returns `IGNORED`. |
| Multiple byte ranges (`bytes=0-0,-1`) | RFC 9110 14.2 ("A server MAY ignore the Range header field.") RFC 9110 17.15 also notes multi-range requests as a denial-of-service risk. | `parse` validates the syntax of each range-spec and returns `IGNORED`. Tana does not generate `multipart/byteranges` responses. |

## Narrower than RFC 9110

| Rule id | Section narrowed | Condition | Response |
|---|---|---|---|
| `RANGE-LENGTH` | none (Tana limit) | The value exceeds 256 bytes. | 400 |
| `RANGE-POSITION` | RFC 9110 14.1.1 (`1*DIGIT`) | A numeric position has more than 18 digits after stripping leading zeros. | 400 |

Additional narrowings and limits:

* `parse` allows SP and HTAB only around commas separating multiple range-specs. Although RFC 9110 14.1.2 includes an example with a space after `=` (`bytes= 0-999, 4500-5499, -1000`), the ABNF grammar in 14.1.1 and 5.6.1.2 does not permit whitespace before the first element, so Tana returns `RANGE-SYNTAX`. WHATWG Fetch's single-range parser has an `allowWhitespace` option for spaces around `=` and `-`, though its header serializer never writes them.
* Values with empty list elements (such as `bytes=0-1,,2-3` or a trailing comma) fail with `RANGE-SYNTAX`, whereas RFC 9110 5.6.1.2 tells recipients to ignore a reasonable number of them.
* Capping positions at 18 digits keeps values within signed 64-bit integer range. The 256-byte header length limit is provisional.

## Satisfiable ranges

`satisfiable?(size)`, `offset(size)`, and `length(size)` implement RFC 9110 14.1.2 for a representation of `size` bytes. An integer range is satisfiable when `first-pos < size`, and a `last-pos` at or beyond the end is clamped to `size - 1`. A suffix range is satisfiable when `suffix-length` is non-zero, and a `suffix-length` greater than `size` selects the entire representation. Returning 416 for an unsatisfiable range is left to the application or file-serving code.

## Unverified

* Media recovery after a dropped response was not successfully captured in Safari (Safari Technology Preview did not issue a retry within 3 seconds before WebDriver failed, and the cause was not investigated).
* It is unverified which current clients emit multi-range requests (PDF viewers have historically done so, though this was not tested).
* It is unverified whether nginx modifies `Range` headers when `proxy_cache` or `slice` is enabled.
* `Tana::FieldValue::Range` does not parse `If-Range`. `send_file` handles `If-Range` directly: it serves the requested range only when `If-Range` is absent or matches the file's strong ETag, and falls back to 200 with the full file for dates or other values (`test_byte_ranges_if_range_and_416`). Resumed downloads in Chrome and Safari send the ETag form.
* Returning 400 for `bytes= 0-1` has not been tested against a client that emits a leading space on its own (curl only sends one if passed explicitly in `-r`).
