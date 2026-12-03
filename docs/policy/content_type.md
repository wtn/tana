# Content-Type policy

This document covers the rules of `Tana::FieldValue::ContentType`, compared against RFC 9110, RFC 2046, WHATWG Fetch, WHATWG MIME Sniffing, and WHATWG Encoding. When `parse` raises a `Tana::Error`, it carries one of the rule ids below. The parser receives the value of the request's single `content-type` field; duplicate `content-type` fields are handled by `Tana::Fields`.

`utf8?` returns `false` when a `charset` parameter is present and is not a recognized label for UTF-8. Server responses for these errors are described below.

## In the server

`Tana::Request#content_type` parses the field lazily when called by the application, and `Tana::Request#form` calls it as well. If the application does not rescue a `Tana::Error` from this parser, `Tana::Server::Session` responds with `:status 400`, `content-type: text/plain`, and the rule id as the body (when the response head has not been sent yet). If the response head has already been sent, the server sends `RST_STREAM` with `INTERNAL_ERROR`. Each such rejection increments `rejected.input` by 1.

When `Tana::Request#form` encounters an `application/x-www-form-urlencoded` or `multipart/form-data` request whose `charset` is not a UTF-8 label, it raises `REQUEST-CHARSET`, and the server answers with `:status 415` and the body `REQUEST-CHARSET`. Other media types are not checked automatically; the application can inspect `content_type.utf8?` directly.

## Captures

Form captures are stored in `chrome-forms.txt` (headless Chrome 158 through HAProxy 3), `curl-forms.txt` (curl 8), `node-forms.txt` (Node 26 fetch), `python-forms.txt` (Python 3.15 urllib), and `ruby-forms.txt` (Ruby `net/http`), and are asserted in `test/test_form_captures.rb`.

| Client and body | `content-type` |
|---|---|
| Chrome form (urlencoded) | `application/x-www-form-urlencoded` |
| Chrome and Node fetch (`URLSearchParams`) | `application/x-www-form-urlencoded;charset=UTF-8` |
| Chrome and Node fetch, Chrome `XMLHttpRequest` (`String`) | `text/plain;charset=UTF-8` |
| Chrome fetch (`Blob` with type `Text/Plain; Charset=UTF-8`) | `text/plain; charset=utf-8` |
| Chrome form and fetch (multipart) | `multipart/form-data; boundary=----WebKitFormBoundary` followed by 16 alphanumeric characters |
| curl `-F` | `multipart/form-data; boundary=` followed by 24 hyphens and 22 alphanumeric characters |
| Node fetch (`FormData`) | `multipart/form-data; boundary=----formdata-undici-0` followed by 11 digits |
| Ruby `net/http` (`set_form`) | `multipart/form-data; boundary=` followed by 54 characters of letters, digits, `-`, and `_` |
| curl `-d`, Python `urllib` with data | `application/x-www-form-urlencoded` (for the body `hello`) |
| Ruby `net/http` with a `String` body | no `content-type` field |

All captured values pass the parser. None of them contain quoted parameter values, trailing semicolons, or repeated parameters.

## Rules of RFC 9110 as written

| Rule id | Section | Condition | Response |
|---|---|---|---|
| `CONTENT-TYPE-SYNTAX` | RFC 9110 8.3.1, 5.6.6, 5.6.2 | The value is not `type "/" subtype` (two tokens) followed by `*( OWS ";" OWS parameter )`; a parameter is missing a token before `=`, missing `=`, or missing a value; SP or HTAB appears adjacent to `=` or `/` or at the start or end of the header; or a byte other than `;`, SP, or HTAB follows a parameter value. | 400 |
| `CONTENT-TYPE-QUOTED-STRING` | RFC 9110 5.6.4 | A quoted-string is missing a closing quote, or contains a byte in `0x00-0x08`, `0x0a-0x1f`, or `0x7f`. | 400 |

The type, subtype, and parameter names are returned in lowercase, since RFC 9110 8.3.1 and 5.6.6 define them as case-insensitive. Parameter values are returned as received, with the surrounding quotes of a quoted-string stripped.

## Narrower than RFC 9110

| Rule id | Section narrowed | Condition | Response |
|---|---|---|---|
| `CONTENT-TYPE-EMPTY-PARAMETER` | RFC 9110 5.6.6 | A `;` is not followed by a parameter (such as `text/html;` or `text/html;;charset=utf-8`). | 400 |
| `CONTENT-TYPE-REPEATED` | RFC 9110 5.6.6 | A parameter name appears more than once (compared case-insensitively). | 400 |
| `CONTENT-TYPE-QUOTED-PAIR` | RFC 9110 5.6.4 | A quoted-string contains a backslash. | 400 |
| `CONTENT-TYPE-OBS-TEXT` | RFC 9110 5.6.4 | A quoted-string contains a byte in `0x80-0xff`. | 400 |
| `CONTENT-TYPE-LENGTH` | none (Tana limit) | The value exceeds 256 bytes. | 400 |
| `CONTENT-TYPE-PARAMETERS` | none (Tana limit) | The value has more than 8 parameters. | 400 |

The reasons and evidence for these narrowings are as follows:

* The RFC grammar (`parameters = *( OWS ";" OWS [ parameter ] )`) allows a trailing or empty `;`. However, the serializer in WHATWG MIME Sniffing 4.5 always appends `;`, name, `=`, and value for each parameter, and never produces a trailing `;`.
* RFC 9110 does not define how to handle repeated parameters. The parser in WHATWG MIME Sniffing 4.4 keeps only the first value for a repeated name, so its serializer never emits duplicates. Allowing two `boundary` or `charset` parameters could cause Tana and an upstream proxy to disagree on which value applies.
* Although the serializer in WHATWG MIME Sniffing 4.5 escapes `"` and `\` with a backslash, neither boundaries nor charset labels contain those bytes. Tana rejects quoted-pairs and obs-text, returning the bytes between the quotes without unescaping.
* A multipart boundary is at most 70 characters (RFC 2046 5.1.1). The limits of 256 bytes and 8 parameters are provisional.

## Wider than what browsers serialize

The serializer in WHATWG MIME Sniffing 4.5 writes lowercase types and subtypes with no space after `;` (`text/plain;charset=UTF-8`). Tana also accepts uppercase letters and optional whitespace around `;`, matching the examples in RFC 9110 8.3.1 (`Text/HTML;Charset="utf-8"`, `text/html; charset="utf-8"`). Scripts can set arbitrary `Content-Type` strings, and Chrome, curl, Node, and Ruby all include a space in `multipart/form-data; boundary=...`.

## Narrower than the WHATWG parser

The "parse a MIME type" algorithm in WHATWG MIME Sniffing 4.4 is designed for browsers parsing responses, and repairs several inputs that Tana rejects: leading and trailing HTTP whitespace, parameters without `=` or with empty values (skipped), trailing text after a quoted value (dropped), unclosed quoted-strings, backslash escapes in quoted-strings, repeated parameters (keeping the first), and invalid parameter names or values (skipped).

## Charset

`utf8?` returns `true` when there is no `charset` parameter, or when `charset` matches one of `unicode-1-1-utf-8`, `unicode11utf8`, `unicode20utf8`, `utf-8`, `utf8`, or `x-unicode20utf8` (case-insensitively). These six labels correspond to the UTF-8 row in WHATWG Encoding 4.2. Unlike the "get an encoding" algorithm in WHATWG Encoding 4.2, `utf8?` does not strip leading or trailing ASCII whitespace, so `charset=" utf-8"` returns `false`.

## Unverified

* Because the captured client set is small, three rejections remain unverified against broader clients: a `;` without a following parameter, repeated parameter names, and backslashes in quoted-strings. None of the captured clients send any of these.
* Firefox, Safari, Go, Java, .NET, Python `requests`, and `httpx` were not captured.
* It is unverified whether HAProxy or nginx modifies `content-type` values in transit.
