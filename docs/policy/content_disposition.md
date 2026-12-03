# Content-Disposition policy

`Tana::FieldValue::ContentDisposition` parses `Content-Disposition` headers on `multipart/form-data` parts against WHATWG HTML 4.10.22.8, RFC 7578, and RFC 2183. Failures raise `Tana::Error` carrying one of the rule ids below. When triggered via `Tana::Request#form`, the server responds with `400` and the rule id.

## What browsers send

Under WHATWG HTML 4.10.22.8, browsers encode field names and filenames in the form's charset and escape only LF (`%0A`), CR (`%0D`), and `"` (`%22`), leaving backslashes and `%` untouched. RFC 7578 4.2 requires disposition type `form-data` with a `name` parameter and forbids RFC 5987 `filename*` parameters.

## Captures

Form captures in `chrome-forms.txt` (Chrome 158 via HAProxy 3), `curl-forms.txt` (curl 8), `node-forms.txt` (Node 26 `fetch`), `python-forms.txt` (Python 3.15 `urllib`), and `ruby-forms.txt` (Ruby `net/http`) are verified in `test/test_form_captures.rb` using the filename `résumé "final" \ x.txt`:

| Client | `filename` sent | Result |
|---|---|---|
| Chrome (form and `fetch`) | `résumé %22final%22 \ x.txt` (UTF-8) | Accepted and decoded to original name |
| curl `-F` | `résumé %22final%22 \ x.txt` | Accepted |
| Node `fetch` | `résumé %22final%22 \ x.txt` | Accepted |
| Ruby `net/http` (`set_form`) | `résumé \"final\" \\ x.txt` | Rejected (`CONTENT-DISPOSITION-SYNTAX`) |

Chrome also encodes quotes in field names as `%22` (`name="na%22me"`) and submits empty file inputs with `filename=""` and `Content-Type: application/octet-stream`. Every capture uses `form-data; name="..."` (plus `; filename="..."` for files) with one space after `;`.

## Known senders refused by Tana

* Ruby `net/http` and Go `mime/multipart` backslash-escape `"` and `\` in filenames. Because Tana treats `\` as a literal byte, `\"` closes the quoted string early and fails with `CONTENT-DISPOSITION-SYNTAX` (a filename with `\` and no `"` is accepted with literal backslashes).
* Older `urllib3` releases emit `filename*` for non-ASCII filenames, which fails `CONTENT-DISPOSITION-PARAMETER`.

Tana does not widen its grammar for these senders.

## Accepted form

A valid header begins with `form-data` (case-insensitive) followed by `;`-separated parameters (optional SP or HTAB after `;`), each formatted as `name="value"`. Parameter values run to the next `"` with `\` treated literally, decoding uppercase `%0A`, `%0D`, and `%22` while leaving other `%` sequences intact.

| Rule id | Section | Condition | Response |
|---|---|---|---|
| `CONTENT-DISPOSITION-SYNTAX` | RFC 2183 2 | Missing disposition type, parameter without `=`, unclosed quote, non-`;` byte after closing quote, trailing `;`, or control bytes (`0x00-0x08`, `0x0a-0x1f`, `0x7f`) inside a value. | 400 |
| `CONTENT-DISPOSITION-TYPE` | RFC 7578 4.2 | Disposition type is not `form-data`. | 400 |
| `CONTENT-DISPOSITION-NAME` | RFC 7578 4.2 | Missing `name` parameter. | 400 |

## Narrower than RFC 2183 and RFC 7578

| Rule id | Section narrowed | Condition | Response |
|---|---|---|---|
| `CONTENT-DISPOSITION-SYNTAX` | RFC 2183 2 | Unquoted parameter value (`name=a`), or SP/HTAB before `;`, around `=`, or at header boundaries. | 400 |
| `CONTENT-DISPOSITION-REPEATED` | RFC 2183 2 | Duplicate `name` or `filename` parameter. | 400 |
| `CONTENT-DISPOSITION-PARAMETER` | RFC 2183 2 | Parameter other than `name` or `filename` (such as `filename*` or `size`). | 400 |
| `CONTENT-DISPOSITION-UTF8` | RFC 7578 4.2, 5.1 | Parameter value is not valid UTF-8. | 400 |
| `CONTENT-DISPOSITION-LENGTH` | Tana limit | Header value exceeds 1,024 bytes (provisional). | 400 |

Rejecting backslash quoted-pairs aligns with WHATWG HTML's `%22` escaping, and requiring UTF-8 aligns with Tana's UTF-8-only text policy.

## Choices

* Because browsers do not escape `%`, literal `%22`, `%0A`, or `%0D` in an original filename cannot be distinguished from escaped characters and decode to `"`, LF, or CR.
* `filename` returns the raw decoded string including any path separators. Applications must sanitize filenames before use (RFC 7578 4.2).

## Unverified

* Firefox, Safari, Go, Java, .NET, Python `requests`, and `httpx` were not captured directly (`safari-forms.txt` and `firefox-forms.txt` match Chrome's escaping in `test/test_form_captures.rb`).
* Whether any modern client emits unquoted parameter values or extra parameters is unverified.
* RFC 5987 and RFC 822 were not consulted directly.
