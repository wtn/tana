# Content-Disposition policy

This document covers the rules of `Tana::FieldValue::ContentDisposition`, which parses the `Content-Disposition` header of a `multipart/form-data` part. The rules are compared against WHATWG HTML 4.10.22.8, RFC 7578, and RFC 2183. When `parse` raises a `Tana::Error`, it carries one of the rule ids below.

Errors from this parser reach the server through `Tana::Request#form`, resulting in a `:status 400` response with the rule id as the body.

## What browsers send

Under the `multipart/form-data` encoding algorithm in WHATWG HTML 4.10.22.8, browsers encode field names and filenames using the form's encoding and replace only LF (`%0A`), CR (`%0D`), and `"` (`%22`). The specification states that user agents must not perform any other escapes, so backslashes and `%` characters are sent as-is. RFC 7578 4.2 requires the disposition type `form-data` and a `name` parameter (for example, `form-data; name="user"`), and prohibits using the `filename*` parameter from RFC 5987.

## Captures

Form captures are stored in `chrome-forms.txt` (headless Chrome 158 through HAProxy 3), `curl-forms.txt` (curl 8), `node-forms.txt` (Node 26 fetch), `python-forms.txt` (Python 3.15 urllib), and `ruby-forms.txt` (Ruby `net/http`), and are asserted in `test/test_form_captures.rb`.

Each client was tested with the filename `résumé "final" \ x.txt`.

| Client | `filename` as sent | Result |
|---|---|---|
| Chrome (form and fetch) | `résumé %22final%22 \ x.txt` (UTF-8) | accepted and decoded back to the original name |
| curl `-F` | `résumé %22final%22 \ x.txt` | accepted |
| Node fetch | `résumé %22final%22 \ x.txt` | accepted |
| Ruby `net/http` (`set_form`) | `résumé \"final\" \\ x.txt` | `CONTENT-DISPOSITION-SYNTAX` |

Chrome also escapes quotes in field names as `%22` (`name="na%22me"`), and sends `filename=""` alongside `Content-Type: application/octet-stream` when a file input is submitted without a file. Every captured header takes the form `form-data; name="..."` or `form-data; name="..."; filename="..."`, with a single space after each `;`.

## Known senders that the rules refuse

* Ruby's `net/http` escapes `"` and `\` with a backslash in filenames (`ruby-forms.txt`). Because Tana treats backslashes as literal bytes in the value, the value terminates at the first escaped quote and fails with `CONTENT-DISPOSITION-SYNTAX`. A filename from Ruby that contains a backslash but no quote is accepted, though it will be read with two backslashes.
* Go's `mime/multipart` escapes quotes and backslashes with a backslash, and older versions of Python's `urllib3` emit `filename*` for non-ASCII filenames. Both behaviors come from prior design review, since Go and `urllib3` were not tested locally.

Tana does not widen its rules to accommodate these senders.

## Accepted form

A valid header starts with `form-data`, followed by zero or more parameters separated by `;` (with optional SP or HTAB after `;`), where each parameter is a name, `=`, and a double-quoted value. The disposition type and parameter names are compared case-insensitively. Parameter values run until the next `"`, with backslashes treated as literal bytes. `name` returns the field name and `filename` returns the filename (or `nil`), with `%0A`, `%0D`, and `%22` decoded (uppercase hex only) and all other sequences left intact.

| Rule id | Section | Condition | Response |
|---|---|---|---|
| `CONTENT-DISPOSITION-SYNTAX` | RFC 2183 section 2 | The value does not match the accepted form: missing disposition type, parameter without `=`, value without a closing quote, a byte other than `;` after a closing quote, a trailing `;` without a parameter, or a byte in `0x00-0x08`, `0x0a-0x1f`, or `0x7f` inside a value. | 400 |
| `CONTENT-DISPOSITION-TYPE` | RFC 7578 4.2 | The disposition type is not `form-data`. | 400 |
| `CONTENT-DISPOSITION-NAME` | RFC 7578 4.2 | The header does not include a `name` parameter. | 400 |

## Narrower than RFC 2183 and RFC 7578

| Rule id | Section narrowed | Condition | Response |
|---|---|---|---|
| `CONTENT-DISPOSITION-SYNTAX` | RFC 2183 section 2 (`value := token / quoted-string`) | A parameter value is an unquoted token (such as `name=a`). | 400 |
| `CONTENT-DISPOSITION-SYNTAX` | RFC 2183 section 2 | SP or HTAB appears before `;`, adjacent to `=`, or at the start or end of the header value. | 400 |
| `CONTENT-DISPOSITION-REPEATED` | RFC 2183 section 2 | `name` or `filename` appears more than once. | 400 |
| `CONTENT-DISPOSITION-PARAMETER` | RFC 2183 section 2 (`disposition-parm`) | A parameter other than `name` or `filename` is present (such as `filename*`, `size`, or `creation-date`). | 400 |
| `CONTENT-DISPOSITION-UTF8` | RFC 7578 4.2 and 5.1 | A parameter value is not valid UTF-8. | 400 |
| `CONTENT-DISPOSITION-LENGTH` | none (Tana limit) | The header value exceeds 1024 bytes. | 400 |

The narrowings rest on the following considerations:

* For quoted-pairs, RFC 2183 imports `quoted-string` from RFC 822, where a backslash escapes the following byte. Because WHATWG HTML encodes quotes as `%22` and does not use backslash escaping, Tana treats `\` as a literal byte. As a result, a sender that writes `\"` for a quote fails with `CONTENT-DISPOSITION-SYNTAX` because the value ends early at the quote.
* For UTF-8, RFC 7578 4.2 notes that deployed systems send non-ASCII filenames "typically UTF-8, although HTML forms will use the charset associated with the form." Version 1 of Tana supports UTF-8 only.
* The 1024-byte length limit is provisional.

## Choices

* Decoding `%22`, `%0A`, and `%0D` is lossy in one direction: a field name or filename containing the literal characters `%22` is sent as `%22` and decoded as `"`, because the encoding algorithm does not escape `%`.
* `filename` returns the value as sent, including any directory separators. Per RFC 7578 4.2, receivers must not use the filename blindly, so sanitization belongs in the application.

## Unverified

* Firefox, Safari, Go, Java, .NET, Python `requests`, and `httpx` were not captured. (Prior to curl 7.81, curl reportedly escaped quotes as `\"`, though this has not been verified locally.)
* It is unverified whether any current client sends parameters other than `name` and `filename`, or sends unquoted parameter values.
* RFC 5987 and RFC 822 were not consulted directly.
