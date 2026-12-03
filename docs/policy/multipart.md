# Multipart policy

This document covers the rules of `Tana::Multipart`, Tana's incremental parser for `multipart/form-data` bodies, compared against WHATWG HTML 4.10.22.8, RFC 7578, and RFC 2046 5.1.1. When `new`, `feed`, or `finish` raises a `Tana::Error`, it carries one of the rule ids below, or a rule id from `docs/policy/content_disposition.md` or `docs/policy/content_type.md` for part headers.

When an application calls `Tana::Request#form` on a `multipart/form-data` request, Tana feeds the request body into the parser using a `Tana::Multipart::Form` sink and returns the text fields as a `Tana::Query`. A `content-type` header without a `boundary` parameter raises `MULTIPART-BOUNDARY-PARAMETER`. If the application does not rescue a `Tana::Error` from this parser, `Tana::Server::Session` responds with `:status 400`, `content-type: text/plain`, and the rule id as the body (when the response head has not been sent yet). If the response head has already been sent, the server sends `RST_STREAM` with `INTERNAL_ERROR`. Each such rejection increments `rejected.input` by 1.

## Accepted form

```
--boundary CRLF
Content-Disposition: form-data; name="..." CRLF
[ Content-Type: ... CRLF ]
CRLF
data
CRLF --boundary CRLF        (the next part)
CRLF --boundary -- [ CRLF ] (the end)
```

An empty multipart body consists of `--boundary--` followed by an optional CRLF. Callers pass the `boundary` parameter from `Content-Type` along with a sink (a subclass of `Tana::Multipart::Sink`). The parser calls `sink.part(name, filename, content_type)` after parsing a part's headers, `sink.data(bytes)` for each chunk of part data, and `sink.part_end` when a part finishes. Because `feed` only holds back the trailing bytes that could begin a delimiter, it does not buffer whole parts in memory.

## The boundary

A valid boundary is 1 to 70 bytes of `bchars` (letters, digits, `'()+_,-./:=?`, and space), and cannot end with a space (RFC 2046 5.1.1). `Tana::Multipart.new` raises `MULTIPART-BOUNDARY-PARAMETER` for invalid boundaries. WHATWG HTML 4.10.22.8 refers to this value simply as the "multipart/form-data boundary string" without specifying a format. In the captures, Chrome 158 generates `----WebKitFormBoundary` plus 16 alphanumeric characters (38 bytes), curl 8 generates 24 hyphens plus 22 alphanumeric characters (46 bytes), Node 26 generates `----formdata-undici-0` plus 11 digits (32 bytes), and Ruby `net/http` generates 54 characters of letters, digits, `-`, and `_`.

Calling `finish` raises `MULTIPART-TRUNCATED` if the closing delimiter (`--boundary--`) has not been seen.

## Captures

Form captures are stored in `chrome-forms.txt` (Chrome 158), `curl-forms.txt` (curl 8), `node-forms.txt` (Node 26), and `ruby-forms.txt` (Ruby `net/http`), and are asserted in `test/test_form_captures.rb`. All four clients begin the body immediately with the first delimiter, write one `Content-Disposition` header per part (plus `Content-Type` on file parts only), and end with a CRLF after the closing delimiter. None of the captured bodies contain a preamble, an epilogue, transport padding after a boundary, folded headers, extra part headers, or `Content-Transfer-Encoding`. The Ruby capture is rejected due to its backslash-escaped filename (`docs/policy/content_disposition.md`).

## Rules of RFC 2046 and RFC 7578 as written

| Rule id | Section | Condition | Response |
|---|---|---|---|
| `MULTIPART-BOUNDARY-PARAMETER` | RFC 2046 5.1.1 (`boundary := 0*69<bchars> bcharsnospace`) | The boundary is empty, exceeds 70 bytes, ends with a space, or contains a byte outside `bchars`. | 400 |
| `MULTIPART-TRUNCATED` | RFC 2046 5.1.1 | The body ends before the closing delimiter. | 400 |
| `MULTIPART-HEADER` | RFC 2046 5.1.1, RFC 822 | A part header line is not a token name followed by `:` and a value, the value contains a byte in `0x00-0x08`, `0x0a-0x1f`, or `0x7f`, or a header line ends with bare LF without CR. | 400 |
| `MULTIPART-DISPOSITION` | RFC 7578 4.2 | A part does not have a `Content-Disposition` header. | 400 |

Any part header other than `Content-Disposition`, `Content-Type`, or `Content-Transfer-Encoding` is syntax-checked and then ignored (per RFC 7578 4.8, other header fields must not be included and must be ignored). Header names are compared case-insensitively.

## Narrower than RFC 2046 and RFC 7578

| Rule id | Section narrowed | Condition | Response |
|---|---|---|---|
| `MULTIPART-PREAMBLE` | RFC 2046 5.1.1 (`preamble`) | The body does not start immediately with `--` and the boundary (including a leading CRLF). | 400 |
| `MULTIPART-EPILOGUE` | RFC 2046 5.1.1 (`epilogue`) | Bytes other than a single CRLF follow the closing delimiter. | 400 |
| `MULTIPART-BOUNDARY` | RFC 2046 5.1.1 (`transport-padding`) | A delimiter is followed by bytes other than CRLF or `--` (including trailing spaces). | 400 |
| `MULTIPART-HEADER-FOLD` | RFC 822 3.1.1 | A part header line starts with SP or HTAB. | 400 |
| `MULTIPART-HEADER-REPEATED` | RFC 7578 4.2, 4.4 | A part has more than one `Content-Disposition` or `Content-Type` header. | 400 |
| `MULTIPART-TRANSFER-ENCODING` | RFC 7578 4.7 | A part includes a `Content-Transfer-Encoding` header. | 400 |
| `MULTIPART-HEADERS` | none (Tana limit) | A single part's headers exceed 4096 bytes (including line endings). | 400 |
| `MULTIPART-PARTS` | none (Tana limit) | The body contains more than 4096 parts. | 400 |

The reasons and evidence for these narrowings are as follows:

* RFC 2046 5.1.1 defined preambles, epilogues, and transport padding for email gateways, whereas WHATWG HTML 4.10.22.8 does not use them.
* RFC 2046 5.1.1 (`body-part := MIME-part-headers [CRLF *OCTET]`) permits a part to end right after its headers. Tana requires the blank line separating headers from body; a delimiter immediately after a header line is parsed as a header line and raises `MULTIPART-HEADER`.
* Although RFC 822 permits header continuation lines starting with SP or HTAB, Tana rejects folded part headers.
* RFC 7578 4.7 deprecates `Content-Transfer-Encoding` and notes that no deployed implementations send it. Ignoring this header would risk passing encoded bytes to the application as raw data.
* RFC 7578 4.3 deprecates nested `multipart/mixed` for multi-file fields. Tana has no special handling for it, so such a part is passed to the sink as a single part containing the nested payload.
* The 4096-part limit matches the pair limit for form bodies in `Tana::Query`. Both the 4096-byte per-part header limit and the 4096-part limit are provisional.

## `Tana::Multipart::Form`

`Tana::Multipart::Form` (`require "tana/multipart/form"`) is a sink that keeps parts without a `filename` parameter in memory as text fields, exposing `count`, `name(i)`, `value(i)`, `[]` (returning the first matching field), and `values`. Parts that include a `filename` parameter are forwarded to the files sink passed to `new` (using the same `part`, `data`, and `part_end` callbacks). `Tana::Multipart::Form` itself does not write any files.

| Rule id | Condition | Response |
|---|---|---|
| `MULTIPART-FIELD-UTF8` | A text field's value is not valid UTF-8. | 400 |
| `MULTIPART-FIELD-LENGTH` | A text field's value exceeds 262,144 bytes (the second argument to `new`). | 400 |
| `MULTIPART-FORM-LENGTH` | The combined names and values of all text fields exceed 1,048,576 bytes (the third argument to `new`). File data is not counted. | 400 |
| `MULTIPART-FILE` | A part has a non-empty `filename` parameter, but no files sink was provided. | 400 |
| `MULTIPART-FILE-NAME` | A part has an empty `filename` parameter yet contains body data (with or without a files sink). | 400 |

A part with an empty `filename` parameter and zero bytes of data is dropped without error, regardless of whether a files sink is configured. Chrome sends this pattern (with `Content-Type: application/octet-stream`) whenever a file input is submitted empty (`chrome-forms.txt`). `Tana::Multipart` still reports the part to its sink, and `Tana::Multipart::Form` performs the drop.

Both text byte limits are provisional. Overall request body size is bounded by the server's request body limit, while per-file limits belong to the files sink.

## `Tana::Server::Uploads`

`Tana::Server::Uploads` (`require "tana/server/uploads"`) is a files sink that writes each uploaded file part to a `Tempfile`, providing `count`, `name(i)`, `filename(i)`, `content_type(i)`, `file(i)`, `size(i)`, `index(name)`, and `close`. Applications pass an instance to `Tana::Request#form`. `Tana::Request` retains a reference to the sink, and `Tana::Server::Session` automatically calls `close` when the request handler finishes (whether after a normal response, stream reset, exception, or timeout). Because `close` unlinks the temporary files, an application that needs to keep an uploaded file must move or copy it before returning. Calling `close` more than once is a no-op. The files are not charged to `max_spooled_body_bytes`: a spooled upload is on disk twice while the app holds both the body and the sink, so allow for `max_body_size` per running upload in the temporary directory. This class requires `tempfile` and is not loaded automatically by `tana/server`.

| Rule id | Condition | Response |
|---|---|---|
| `MULTIPART-FILES` | The body contains more than 64 file parts (the first argument to `new`). | 400 |
| `MULTIPART-FILE-LENGTH` | A single file exceeds 104,857,600 bytes (the second argument to `new`). | 400 |

Both limits are provisional.

## Choices

* `sink.data` receives a `BINARY` String. The core parser does not validate part payloads as UTF-8, does not interpret `_charset_` fields (RFC 7578 4.6), and imposes no byte limit on individual parts or the overall body. Total body size is enforced by the server, and text-field limits are enforced by the sink.
* Each part's `Content-Type` header is validated with `Tana::FieldValue::ContentType` and passed to the sink as received.
* Once a `Tana::Error` has been raised, any further calls to `feed` or `finish` raise `MULTIPART-STATE` to signal misuse after failure (this rule does not map to its own HTTP status).

## Unverified

* Firefox, Safari, Go, Java, .NET, Python `requests`, and `httpx` were not captured.
* It is unverified whether clients outside the four captured send multipart bodies without a trailing CRLF, with a preamble, or with headers other than `Content-Disposition` and `Content-Type`.
* What Firefox and Safari send for an empty file input has not been captured.
* RFC 822 was not consulted directly; header line and folding rules are based on RFC 2046 and prior reference.
* The web-platform-tests under `html/semantics/forms` were not run.
* Parser throughput and memory allocations have not been benchmarked.
