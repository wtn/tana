# Multipart policy

The rules of `Tana::Multipart`, the incremental parser for a `multipart/form-data` body. A `Tana::Error` from `new`, `feed` or `finish` carries the rule id of one entry below, or a rule id of `policy/content_disposition.md` or `policy/content_type.md` for a part header. The text of WHATWG HTML 4.10.22.8 (last updated 3 December 2026), RFC 7578 and RFC 2046 5.1.1 was compared on 2026-12-03.

`Tana::Request#form` feeds a `multipart/form-data` body to the parser with a `Tana::Multipart::Form` sink when the app calls it, and returns the text fields as a `Tana::Query`. A `content-type` with no `boundary` parameter raises `MULTIPART-BOUNDARY-PARAMETER`. `Tana::Server::Session` answers a `Tana::Error` with this rule id that an app did not rescue: `:status 400` with the rule id as the body and `content-type: text/plain` while the response head is unsent, and `RST_STREAM` with `INTERNAL_ERROR` after the response head. Each such answer adds 1 to the counter `rejected.input`.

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

A body with no part is `--boundary--` and an optional CRLF. The caller passes the `boundary` parameter of `Content-Type` and a sink, a subclass of `Tana::Multipart::Sink`. The parser calls `sink.part(name, filename, content_type)` at the end of the part headers, `sink.data(bytes)` for each piece of part data, and `sink.part_end`. `feed` holds back at most the last bytes that could start a delimiter, so the parser does not buffer a part.

## The boundary

The boundary is 1 to 70 bytes of `bchars` (letters, digits, `'()+_,-./:=?` and space), and the last byte is not a space (RFC 2046 5.1.1). `Tana::Multipart.new` raises `MULTIPART-BOUNDARY-PARAMETER` for another value. WHATWG HTML 4.10.22.8 calls the value the "multipart/form-data boundary string" and gives no format. The captured boundaries: Chrome 158 writes `----WebKitFormBoundary` and 16 letters or digits (38 bytes), curl 8.7.1 writes 24 hyphens and 22 letters or digits (46 bytes), Node 26.14.0 writes `----formdata-undici-0` and 11 digits (32 bytes), and Ruby net/http writes 54 characters of letters, digits, `-` and `_`.

`finish` raises `MULTIPART-TRUNCATED` when the closing delimiter (`--`, the boundary, `--`) was not read.

## Captures

The forms captures are `chrome-forms.txt`, `curl-forms.txt`, `node-forms.txt` and `ruby-forms.txt`, recorded on 2026-12-03 and asserted in `test/test_form_captures.rb`. The four clients start the body with the first delimiter, write one `Content-Disposition` header per part and a `Content-Type` header for a file part alone, and end the body with a CRLF after the closing delimiter. No captured body has a preamble, an epilogue, padding after a boundary, a folded header, another part header or a `Content-Transfer-Encoding` header. The Ruby body is refused for the file name escape described in `policy/content_disposition.md`.

## Rules of RFC 2046 and RFC 7578 as written

| Rule id | Section | Condition | Response |
|---|---|---|---|
| `MULTIPART-BOUNDARY-PARAMETER` | RFC 2046 5.1.1 (`boundary := 0*69<bchars> bcharsnospace`) | The boundary is empty, longer than 70 bytes, ends with a space, or has a byte outside `bchars`. | 400 |
| `MULTIPART-TRUNCATED` | RFC 2046 5.1.1 | The body ends before the closing delimiter. | 400 |
| `MULTIPART-HEADER` | RFC 2046 5.1.1, RFC 822 | A part header line is not a name of token characters, `:` and a value, or the value has a byte in 0x00-0x08, 0x0a-0x1f or 0x7f. A line that ends with LF and no CR is in this rule. | 400 |
| `MULTIPART-DISPOSITION` | RFC 7578 4.2 | A part has no `Content-Disposition` header. | 400 |

A header of a part other than `Content-Disposition`, `Content-Type` and `Content-Transfer-Encoding` is checked as a header line and ignored (RFC 7578 4.8: other header fields "MUST NOT be included and MUST be ignored"). Header names are compared without case.

## Narrower than RFC 2046 and RFC 7578

| Rule id | Section narrowed | Condition | Response |
|---|---|---|---|
| `MULTIPART-PREAMBLE` | RFC 2046 5.1.1 (`preamble`) | The body does not start with `--` and the boundary. A CRLF before the first delimiter is in this rule. | 400 |
| `MULTIPART-EPILOGUE` | RFC 2046 5.1.1 (`epilogue`) | A byte other than one CRLF follows the closing delimiter. | 400 |
| `MULTIPART-BOUNDARY` | RFC 2046 5.1.1 (`transport-padding`) | A delimiter is followed by bytes other than CRLF or `--`. Spaces after the boundary are in this rule. | 400 |
| `MULTIPART-HEADER-FOLD` | RFC 822 3.1.1 | A part header line starts with SP or HTAB. | 400 |
| `MULTIPART-HEADER-REPEATED` | RFC 7578 4.2, 4.4 | A part has two `Content-Disposition` headers or two `Content-Type` headers. | 400 |
| `MULTIPART-TRANSFER-ENCODING` | RFC 7578 4.7 | A part has a `Content-Transfer-Encoding` header. | 400 |
| `MULTIPART-HEADERS` | none (Tana limit) | The headers of one part are longer than 4096 bytes, with the line ends. | 400 |
| `MULTIPART-PARTS` | none (Tana limit) | The body has more than 4096 parts. | 400 |

The narrowings and the evidence for each:

- Preamble, epilogue and transport padding. The encoding algorithm of WHATWG HTML 4.10.22.8 returns the encoding of the entry list "using the rules described by RFC 7578" and names no preamble or epilogue. RFC 2046 5.1.1 defines the three for mail gateways.
- A part with headers and no empty line. RFC 2046 5.1.1 has `body-part := MIME-part-headers [CRLF *OCTET]`, so a part may end after its headers. Tana requires the empty line: a delimiter directly after a header line is read as a header line and gets `MULTIPART-HEADER`.
- Folded headers. The mail grammar lets a header continue on a line that starts with SP or HTAB; Tana rejects folded lines.
- `Content-Transfer-Encoding`. RFC 7578 4.7 deprecates the header and says "no deployed implementations that send such bodies have been discovered". Ignoring the header would hand encoded bytes to the app as data.
- Nested `multipart/mixed` for several files of one field (RFC 7578 4.3 calls the form deprecated). The parser has no special case: such a part is one part whose data is the nested body.
- Limits. 4096 parts is the pair limit of a form body in `Tana::Query`. 4096 bytes of headers per part and 4096 parts are provisional.

## Tana::Multipart::Form

`Tana::Multipart::Form` (`require "tana/multipart/form"`) is a sink that keeps the parts with no `filename` parameter as text fields in memory, with `count`, `name(i)`, `value(i)`, `[]` (the first field with the name) and `values`. A part with a `filename` parameter goes to the files sink that the caller passes to `new`, with the same `part`, `data` and `part_end` calls. The form writes no file.

| Rule id | Condition | Response |
|---|---|---|
| `MULTIPART-FIELD-UTF8` | The value of a text field is not UTF-8. | 400 |
| `MULTIPART-FIELD-LENGTH` | The value of a text field is longer than 262144 bytes (the second argument of `new`). | 400 |
| `MULTIPART-FORM-LENGTH` | The names and values of the text fields together are longer than 1048576 bytes (the third argument of `new`). File data is not counted. | 400 |
| `MULTIPART-FILE` | A part has a `filename` parameter that is not empty and the form has no files sink. | 400 |
| `MULTIPART-FILE-NAME` | A part has an empty `filename` parameter and data, with or without a files sink. | 400 |

A part with an empty `filename` parameter and no data is dropped, with or without a files sink: Chrome 158 sends such a part, with `Content-Type: application/octet-stream`, for a file input with no file (`chrome-forms.txt`). `Tana::Multipart` reports the part to its sink, and the drop is in `Tana::Multipart::Form`.

The two byte limits are provisional. The total size of the body is bounded by the request body limit of the server, and a limit on file data belongs to the files sink.

## Tana::Server::Uploads

`Tana::Server::Uploads` (`require "tana/server/uploads"`) is a files sink that writes each file part to a Tempfile, with `count`, `name(i)`, `filename(i)`, `content_type(i)`, `file(i)`, `size(i)`, `index(name)` and `close`. An app passes one to `Tana::Request#form`. `Tana::Request` keeps the sink, and `Tana::Server::Session` calls `close` on the sink when the app call ends, after a finished response, a reset, an app exception or a timeout. `close` removes the files, so an app that keeps a file moves or copies the file before the app returns. A second `close` changes nothing. The class requires `tempfile` and is not loaded by `tana/server`.

| Rule id | Condition | Response |
|---|---|---|
| `MULTIPART-FILES` | The body has more than 64 file parts (the first argument of `new`). | 400 |
| `MULTIPART-FILE-LENGTH` | A file is longer than 104857600 bytes (the second argument of `new`). | 400 |

The two limits are provisional.

## Choices

- `sink.data` gets a BINARY String. The parser does not check part data as UTF-8, does not read a `_charset_` field (RFC 7578 4.6), and applies no size limit to a part or to the body. The size limit of the request body is a rule of the server, and a limit for a text field is the choice of the sink.
- The `Content-Type` of a part is checked with `Tana::FieldValue::ContentType` and passed to the sink as received.
- After a `Tana::Error`, `feed` and `finish` raise `MULTIPART-STATE`, which marks a call after an error and has no response of its own.

## Unverified

- Firefox, Safari, Go, Java, .NET, Python requests and httpx were not captured.
- Whether a client outside the four captured sends a body with no CRLF after the closing delimiter, a preamble, or a header other than `Content-Disposition` and `Content-Type`.
- What Firefox and Safari send for a file input with no file.
- RFC 822 was not fetched; the header line and folding rules are cited from RFC 2046 and from memory.
- The web-platform-tests in `html/semantics/forms` were not run.
- Throughput and allocations of the parser were not measured.
