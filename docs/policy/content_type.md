# Content-Type policy

`Tana::FieldValue::ContentType` parses a request's single `content-type` header against RFC 9110, RFC 2046, WHATWG Fetch, WHATWG MIME Sniffing, and WHATWG Encoding (duplicate `content-type` fields are rejected earlier by `Tana::Fields`).

`Tana::Request#content_type` and `Tana::Request#form` invoke this parser lazily. Unhandled `Tana::Error` exceptions increment `rejected.input` and return `400` with the rule id (or `RST_STREAM` with `INTERNAL_ERROR` after the response head). When `Tana::Request#form` receives a form media type whose `charset` is not UTF-8, it raises `REQUEST-CHARSET`, which returns `415`. Other media types are not checked automatically, though applications can check `content_type.utf8?`.

## Captures

Form captures in `chrome-forms.txt` (Chrome 158 via HAProxy 3), `curl-forms.txt` (curl 8), `node-forms.txt` (Node 26 `fetch`), `python-forms.txt` (Python 3.15 `urllib`), and `ruby-forms.txt` (Ruby `net/http`) are verified in `test/test_form_captures.rb`:

| Client and body | `content-type` |
|---|---|
| Chrome form (urlencoded); curl `-d`; Python `urllib` data | `application/x-www-form-urlencoded` |
| Chrome and Node `fetch` (`URLSearchParams`) | `application/x-www-form-urlencoded;charset=UTF-8` |
| Chrome and Node `fetch`, Chrome `XMLHttpRequest` (`String`) | `text/plain;charset=UTF-8` |
| Chrome `fetch` (`Blob` typed `Text/Plain; Charset=UTF-8`) | `text/plain; charset=utf-8` |
| Chrome form and `fetch` (multipart) | `multipart/form-data; boundary=----WebKitFormBoundary` + 16 alphanumeric chars |
| curl `-F` | `multipart/form-data; boundary=` + 24 hyphens and 22 alphanumeric chars |
| Node `fetch` (`FormData`) | `multipart/form-data; boundary=----formdata-undici-0` + 11 digits |
| Ruby `net/http` (`set_form`) | `multipart/form-data; boundary=` + 54 alphanumeric, `-`, and `_` chars |
| Ruby `net/http` (`String` body) | Omitted |

Every captured value passes with no quoted values, trailing semicolons, or repeated parameters.

## Rules of RFC 9110 as written

| Rule id | Section | Condition | Response |
|---|---|---|---|
| `CONTENT-TYPE-SYNTAX` | RFC 9110 8.3.1, 5.6.6, 5.6.2 | Value is not `type "/" subtype *( OWS ";" OWS parameter )`; missing parameter name, `=`, or value; SP/HTAB adjacent to `=` or `/` or at header ends; or invalid byte after a parameter value. | 400 |
| `CONTENT-TYPE-QUOTED-STRING` | RFC 9110 5.6.4 | Unclosed quoted-string, or control byte (`0x00-0x08`, `0x0a-0x1f`, `0x7f`) inside quotes. | 400 |

Type, subtype, and parameter names are normalized to lowercase (RFC 9110 8.3.1 and 5.6.6). Parameter values keep their original casing with outer quotes stripped.

## Narrower than RFC 9110

| Rule id | Section narrowed | Condition | Response |
|---|---|---|---|
| `CONTENT-TYPE-EMPTY-PARAMETER` | RFC 9110 5.6.6 | Trailing or empty `;` (`text/html;` or `text/html;;charset=utf-8`). | 400 |
| `CONTENT-TYPE-REPEATED` | RFC 9110 5.6.6 | Duplicate parameter name (case-insensitive). | 400 |
| `CONTENT-TYPE-QUOTED-PAIR` | RFC 9110 5.6.4 | Backslash inside a quoted-string. | 400 |
| `CONTENT-TYPE-OBS-TEXT` | RFC 9110 5.6.4 | Byte in `0x80-0xff` inside a quoted-string. | 400 |
| `CONTENT-TYPE-LENGTH` | Tana limit | Value exceeds 256 bytes. | 400 |
| `CONTENT-TYPE-PARAMETERS` | Tana limit | More than 8 parameters. | 400 |

WHATWG MIME Sniffing 4.5 never emits empty parameters or duplicates, and rejecting duplicate `boundary` or `charset` parameters prevents proxy/application disagreements. Because valid boundaries (up to 70 chars per RFC 2046 5.1.1) and charset labels never require `"` or `\`, Tana rejects quoted-pairs and `obs-text`. The 256-byte and 8-parameter limits are provisional.

## Wider and narrower than WHATWG MIME Sniffing

Unlike the WHATWG serializer (`text/plain;charset=UTF-8`), Tana accepts uppercase letters and optional whitespace around `;` per RFC 9110 8.3.1, matching `multipart/form-data; boundary=...` sent by browsers and CLI tools. Conversely, unlike the lenient WHATWG browser response parser (section 4.4), Tana rejects leading/trailing whitespace, malformed or unclosed parameters, backslash escapes, and duplicate parameters instead of repairing or skipping them.

## Charset

`utf8?` returns `true` when `charset` is absent or case-insensitively matches one of the six WHATWG Encoding 4.2 UTF-8 labels (`unicode-1-1-utf-8`, `unicode11utf8`, `unicode20utf8`, `utf-8`, `utf8`, or `x-unicode20utf8`). Unlike WHATWG Encoding 4.2, `utf8?` does not trim whitespace inside quotes, so `charset=" utf-8"` returns `false`.

## Unverified

* Rejecting trailing `;`, repeated parameters, and backslash escapes has not been tested against Go, Java, .NET, Python `requests`, or `httpx`.
* Whether HAProxy or nginx rewrites `content-type` headers in transit is unverified.
