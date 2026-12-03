# Multipart policy

`Tana::Multipart` incrementally parses `multipart/form-data` bodies against WHATWG HTML 4.10.22.8, RFC 7578, and RFC 2046 5.1.1. Errors raise `Tana::Error` with one of the rule ids below (or a part-header rule id from [content_disposition.md](content_disposition.md) or [content_type.md](content_type.md)).

When `Tana::Request#form` parses a `multipart/form-data` body, a missing `boundary` parameter raises `MULTIPART-BOUNDARY-PARAMETER`. Unhandled `Tana::Error` exceptions increment `rejected.input` and return `400` with the rule id (or `RST_STREAM` with `INTERNAL_ERROR` after the response head).

## Accepted wire format

```
--boundary CRLF
Content-Disposition: form-data; name="..." CRLF
[ Content-Type: ... CRLF ]
CRLF
data
CRLF --boundary CRLF
CRLF --boundary-- [ CRLF ]
```

An empty body is `--boundary--` with an optional trailing CRLF. Boundaries must be 1 to 70 `bchars` bytes (letters, digits, `'()+_,-./:=?`, and space) without a trailing space (RFC 2046 5.1.1). `Tana::Multipart` streams chunks to a `Tana::Multipart::Sink` (`part`, `data`, `part_end`), retaining only enough trailing bytes to match a split delimiter. Calling `finish` before `--boundary--` raises `MULTIPART-TRUNCATED`, and calling `feed` or `finish` after any error raises `MULTIPART-STATE`.

## Captures

Asserted in `test/test_form_captures.rb` across Chrome 158, curl 8, Node 26, and Ruby `net/http`: all four start immediately with `--boundary`, emit `Content-Disposition` (plus `Content-Type` on file parts), and finish with CRLF after `--boundary--`, with no preamble, epilogue, transport padding, folded headers, or `Content-Transfer-Encoding` (Ruby's capture fails `CONTENT-DISPOSITION-SYNTAX` due to backslash-escaped quotes).

## Rules of RFC 2046 and RFC 7578 as written

| Rule id | Section | Condition | Response |
|---|---|---|---|
| `MULTIPART-BOUNDARY-PARAMETER` | RFC 2046 5.1.1 | Missing, empty, `> 70`-byte, space-terminated, or non-`bchars` boundary. | 400 |
| `MULTIPART-TRUNCATED` | RFC 2046 5.1.1 | Body ends before `--boundary--`. | 400 |
| `MULTIPART-HEADER` | RFC 2046 5.1.1, RFC 822 | Invalid part header syntax, control bytes (`0x00-0x08`, `0x0a-0x1f`, `0x7f`), missing blank line before data, or bare LF. | 400 |
| `MULTIPART-DISPOSITION` | RFC 7578 4.2 | Part omits `Content-Disposition`. | 400 |

Part headers other than `Content-Disposition`, `Content-Type` (validated via `Tana::FieldValue::ContentType`), and `Content-Transfer-Encoding` are syntax-checked and ignored (RFC 7578 4.8).

## Narrower than RFC 2046 and RFC 7578

| Rule id | Section narrowed | Condition | Response |
|---|---|---|---|
| `MULTIPART-PREAMBLE` | RFC 2046 5.1.1 | Body does not begin immediately with `--boundary` (rejects preambles and leading CRLF). | 400 |
| `MULTIPART-EPILOGUE` | RFC 2046 5.1.1 | Bytes other than a single optional CRLF follow `--boundary--`. | 400 |
| `MULTIPART-BOUNDARY` | RFC 2046 5.1.1 | Transport padding or bytes other than CRLF or `--` follow a boundary. | 400 |
| `MULTIPART-HEADER-FOLD` | RFC 822 3.1.1 | Part header line begins with SP or HTAB. | 400 |
| `MULTIPART-HEADER-REPEATED` | RFC 7578 4.2, 4.4 | Duplicate `Content-Disposition` or `Content-Type` in one part. | 400 |
| `MULTIPART-TRANSFER-ENCODING` | RFC 7578 4.7 | Part includes deprecated `Content-Transfer-Encoding`. | 400 |
| `MULTIPART-HEADERS` | Tana limit | Part headers exceed 4,096 bytes (provisional). | 400 |
| `MULTIPART-PARTS` | Tana limit | Body exceeds 4,096 parts (provisional). | 400 |

Preambles, epilogues, and folded headers originate from email MIME and are unused by WHATWG HTML 4.10.22.8. Rejecting deprecated `Content-Transfer-Encoding` prevents passing un-decoded transfer payloads as raw data, while deprecated `multipart/mixed` parts pass through unsplit as single parts.

## `Tana::Multipart::Form` and `Tana::Server::Uploads`

`Tana::Multipart::Form` stores non-file parts in memory (`[]`, `values`, `count`, `name`, `value`) without interpreting `_charset_` fields, and forwards parts carrying `filename` to an optional files sink. Empty file inputs (`filename=""` with 0 bytes, as sent by Chrome) are dropped silently:

| Rule id | Component | Condition | Response |
|---|---|---|---|
| `MULTIPART-FIELD-UTF8` | `Multipart::Form` | Text field value is not valid UTF-8. | 400 |
| `MULTIPART-FIELD-LENGTH` | `Multipart::Form` | Single text field exceeds 262,144 bytes (provisional). | 400 |
| `MULTIPART-FORM-LENGTH` | `Multipart::Form` | Combined text field names and values exceed 1,048,576 bytes (provisional). | 400 |
| `MULTIPART-FILE` | `Multipart::Form` | Non-empty `filename` arrives without a configured files sink. | 400 |
| `MULTIPART-FILE-NAME` | `Multipart::Form` | Empty `filename=""` arrives with non-empty body data. | 400 |
| `MULTIPART-FILES` | `Server::Uploads` | More than 64 file parts (provisional). | 400 |
| `MULTIPART-FILE-LENGTH` | `Server::Uploads` | Single uploaded file exceeds 104,857,600 bytes (provisional). | 400 |

`Tana::Server::Uploads` (`require "tana/server/uploads"`, CRuby only) writes each file part to a `Tempfile` and is closed automatically by `Tana::Server::Session` when the request ends, unlinking the files unless moved or copied by the application. Upload files are not counted against `max_spooled_body_bytes`, so reserve `TMPDIR` space for both the spooled request body and extracted upload files during active uploads.

## Unverified

* Direct multipart captures from Go, Java, .NET, Python `requests`, and `httpx`, empty file inputs in Firefox and Safari, `web-platform-tests` form suites, and dedicated multipart throughput benchmarks have not been run.
