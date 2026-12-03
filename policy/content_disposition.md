# Content-Disposition policy

The rules of `Tana::FieldValue::ContentDisposition`, the parser for the `Content-Disposition` header of a `multipart/form-data` part. A `Tana::Error` from `parse` carries the rule id of one entry below. The text of WHATWG HTML 4.10.22.8 (last updated 3 December 2026), RFC 7578 and RFC 2183 was compared on 2026-12-03.

A rule id of this file reaches the server through `Tana::Request#form`, and the response is `:status 400` with the rule id as the body.

## What a browser sends

The multipart/form-data encoding algorithm of WHATWG HTML 4.10.22.8 encodes field names and file names with the encoding of the form and then replaces LF with `%0A`, CR with `%0D` and `"` with `%22`: "The user agent must not perform any other escapes." A backslash and a `%` are therefore sent as they are. RFC 7578 4.2 requires the disposition type `form-data` and a `name` parameter, gives the example `form-data; name="user"`, and says the `filename*` parameter of RFC 5987 "MUST NOT be used".

## Captures

The forms captures are `chrome-forms.txt` (Chrome 158 headless, through HAProxy), `curl-forms.txt` (curl 8.7.1), `node-forms.txt` (Node 26.14.0 fetch), `python-forms.txt` (Python 3.15 urllib) and `ruby-forms.txt` (Ruby net/http), recorded on 2026-12-03 and asserted in `test/test_form_captures.rb`.

The file name in each client is `résumé "final" \ x.txt`.

| Client | `filename` as sent | Result |
|---|---|---|
| Chrome 158, form and fetch | `résumé %22final%22 \ x.txt` (UTF-8) | accepted, decoded to the name |
| curl 8.7.1 `-F` | `résumé %22final%22 \ x.txt` | accepted |
| Node 26.14.0 fetch | `résumé %22final%22 \ x.txt` | accepted |
| Ruby net/http `set_form` | `résumé \"final\" \\ x.txt` | `CONTENT-DISPOSITION-SYNTAX` |

Chrome also writes a quote in a field name as `%22` (`name="na%22me"`), and writes `filename=""` with `Content-Type: application/octet-stream` for a file input with no file. Each captured value has the form `form-data; name="..."` or `form-data; name="..."; filename="..."`, with one space after `;`.

## Known senders that the rules refuse

- Ruby net/http writes a backslash before `"` and before `\` in a file name (`ruby-forms.txt`). Tana reads the backslash as a byte of the value, so the value ends at the first escaped quote and the request gets `CONTENT-DISPOSITION-SYNTAX`. A Ruby file name with a backslash and no quote is accepted and read with two backslashes.
- Go `mime/multipart` escapes a quote and a backslash with a backslash, and older Python urllib3 writes `filename*` for a non-ASCII file name. Both are reported by the design review from memory; Go and urllib3 are not installed here and were not captured.

The rules are not widened for these senders.

## Accepted form

`form-data`, then zero or more of `;`, optional SP or HTAB, a parameter name, `=`, and a value in double quotes. The disposition type and the parameter names are compared without case. A value runs to the next `"`, and a backslash is a byte of the value. `name` returns the field name and `filename` returns the file name or nil, each with `%0A`, `%0D` and `%22` decoded (uppercase hex only) and no other escape decoded.

| Rule id | Section | Condition | Response |
|---|---|---|---|
| `CONTENT-DISPOSITION-SYNTAX` | RFC 2183 section 2 | The value is not the form above: no disposition type, a parameter with no `=`, a value with no closing quote, a byte after the closing quote other than `;`, a `;` with no parameter after it, or a byte in 0x00-0x08, 0x0a-0x1f or 0x7f in a value. | 400 |
| `CONTENT-DISPOSITION-TYPE` | RFC 7578 4.2 | The disposition type is not `form-data`. | 400 |
| `CONTENT-DISPOSITION-NAME` | RFC 7578 4.2 | The value has no `name` parameter. | 400 |

## Narrower than RFC 2183 and RFC 7578

| Rule id | Section narrowed | Condition | Response |
|---|---|---|---|
| `CONTENT-DISPOSITION-SYNTAX` | RFC 2183 section 2 (`value := token / quoted-string`) | A parameter value is a token with no quotes (`name=a`). | 400 |
| `CONTENT-DISPOSITION-SYNTAX` | RFC 2183 section 2 | SP or HTAB before `;`, next to `=`, or at the start or the end of the value. | 400 |
| `CONTENT-DISPOSITION-REPEATED` | RFC 2183 section 2 | `name` or `filename` occurs twice. | 400 |
| `CONTENT-DISPOSITION-PARAMETER` | RFC 2183 section 2 (`disposition-parm`) | A parameter other than `name` and `filename`: `filename*`, `size`, `creation-date`. | 400 |
| `CONTENT-DISPOSITION-UTF8` | RFC 7578 4.2 and 5.1 | A value is not UTF-8. | 400 |
| `CONTENT-DISPOSITION-LENGTH` | none (Tana limit) | The value is longer than 1024 bytes. | 400 |

- quoted-pair. RFC 2183 takes `quoted-string` from RFC 822, where a backslash escapes the next byte. WHATWG HTML writes `%22` for a quote and no backslash escape, so Tana reads `\` as a byte of the value. A sender that writes `\"` for a quote in a file name gets `CONTENT-DISPOSITION-SYNTAX`, because the value ends at the quote.
- UTF-8. RFC 7578 4.2 says deployed systems send file names with bytes outside US-ASCII, "typically UTF-8, although HTML forms will use the charset associated with the form". Version 1 of Tana supports UTF-8 only.
- 1024 bytes is provisional.

## Choices

- Decoding `%22`, `%0A` and `%0D` is lossy in one direction: a field name or a file name with the literal text `%22` is sent as `%22` and is read as `"`. The encoding algorithm has no escape for `%`.
- `filename` returns the value as sent, with directory separators. RFC 7578 4.2 says a receiver must not use the file name blindly; the check belongs to the app.

## Unverified

- Firefox, Safari, Go, Java, .NET, Python requests and httpx were not captured. From memory and not checked: curl before 7.81 wrote `\"` for a quote.
- Whether a current client sends a parameter other than `name` and `filename`, or a value with no quotes.
- RFC 5987 and RFC 822 were not fetched.
