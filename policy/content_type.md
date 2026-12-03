# Content-Type policy

The rules of `Tana::FieldValue::ContentType`. A `Tana::Error` from `parse` carries the rule id of one entry below. The parser takes the value of the one `content-type` field of a request; a second `content-type` field is a rule of `Tana::Fields`. The text of RFC 9110, of RFC 2046, of WHATWG Fetch (commit snapshot d6b1dec85d149401525a3b0f16fe1022a8733218, "extract a body"), of WHATWG MIME Sniffing (commit snapshot 8c02bf111d8b03c62bfae5ac7f5dec5748ed0b58, last updated 2 December 2026) and of WHATWG Encoding (commit snapshot 7d2e3e08e11f57ba1b080390b490d53648c6f69c, last updated 20 November 2026) was compared on 2026-12-03.

`utf8?` returns false for a charset that is not a label of UTF-8. The responses are in the section "In the server".

## In the server

`Tana::Request#content_type` parses the field when the app calls it, and `Tana::Request#form` calls it. `Tana::Server::Session` answers a `Tana::Error` with a rule id of this file that an app did not rescue: `:status 400` with the rule id as the body and `content-type: text/plain` while the response head is unsent, and `RST_STREAM` with `INTERNAL_ERROR` after the response head. Each such answer adds 1 to the counter `rejected.input`.

`Tana::Request#form` raises `REQUEST-CHARSET` for an `application/x-www-form-urlencoded` or `multipart/form-data` request whose `charset` is not a label of UTF-8, and the server answers `:status 415` with the body `REQUEST-CHARSET`. A request with another media type is not checked: the app reads `content_type.utf8?`.

## Captures

The forms captures are `chrome-forms.txt` (Chrome 158 headless, through HAProxy), `curl-forms.txt` (curl 8.7.1), `node-forms.txt` (Node 26.14.0 fetch), `python-forms.txt` (Python 3.15 urllib) and `ruby-forms.txt` (Ruby net/http), recorded on 2026-12-03 and asserted in `test/test_form_captures.rb`.

| Client and body | `content-type` |
|---|---|
| Chrome form, urlencoded | `application/x-www-form-urlencoded` |
| Chrome and Node fetch, `URLSearchParams` | `application/x-www-form-urlencoded;charset=UTF-8` |
| Chrome and Node fetch, Chrome XMLHttpRequest, String | `text/plain;charset=UTF-8` |
| Chrome fetch, Blob with the type `Text/Plain; Charset=UTF-8` | `text/plain; charset=utf-8` |
| Chrome form and fetch, multipart | `multipart/form-data; boundary=----WebKitFormBoundary` and 16 letters or digits |
| curl `-F` | `multipart/form-data; boundary=` and 24 hyphens and 22 letters or digits |
| Node fetch, `FormData` | `multipart/form-data; boundary=----formdata-undici-0` and 11 digits |
| Ruby net/http `set_form` | `multipart/form-data; boundary=` and 54 characters of letters, digits, `-` and `_` |
| curl `-d`, Python urllib with data | `application/x-www-form-urlencoded` (for the body `hello`) |
| Ruby net/http with a String body | no `content-type` field |

Each captured value passes the parser, and none has a quoted value, a trailing `;` or a repeated parameter.

## Rules of RFC 9110 as written

| Rule id | Section | Condition | Response |
|---|---|---|---|
| `CONTENT-TYPE-SYNTAX` | RFC 9110 8.3.1, 5.6.6, 5.6.2 | The value is not `type "/" subtype` with two tokens, followed by `*( OWS ";" OWS parameter )`; a parameter has no token before `=`, no `=`, or no value; SP or HTAB is next to `=` or `/`, or at the start or the end of the value; a byte other than `;`, SP or HTAB follows a value. | 400 |
| `CONTENT-TYPE-QUOTED-STRING` | RFC 9110 5.6.4 | A quoted-string has no closing quote, or has a byte in 0x00-0x08, 0x0a-0x1f or 0x7f. | 400 |

The type, the subtype and the parameter names are returned in lowercase (RFC 9110 8.3.1 and 5.6.6 say the three are case-insensitive). A parameter value is returned as received, with the quotes of a quoted-string removed.

## Narrower than RFC 9110

| Rule id | Section narrowed | Condition | Response |
|---|---|---|---|
| `CONTENT-TYPE-EMPTY-PARAMETER` | RFC 9110 5.6.6 | A `;` has no parameter after it (`text/html;`, `text/html;;charset=utf-8`). | 400 |
| `CONTENT-TYPE-REPEATED` | RFC 9110 5.6.6 | A parameter name occurs twice. Names are compared without case. | 400 |
| `CONTENT-TYPE-QUOTED-PAIR` | RFC 9110 5.6.4 | A quoted-string has a backslash. | 400 |
| `CONTENT-TYPE-OBS-TEXT` | RFC 9110 5.6.4 | A quoted-string has a byte in 0x80-0xff. | 400 |
| `CONTENT-TYPE-LENGTH` | none (Tana limit) | The value is longer than 256 bytes. | 400 |
| `CONTENT-TYPE-PARAMETERS` | none (Tana limit) | The value has more than 8 parameters. | 400 |

The narrowings and the evidence for each:

- Empty parameter. The grammar `parameters = *( OWS ";" OWS [ parameter ] )` permits a `;` with no parameter. The serializer of WHATWG MIME Sniffing 4.5 appends `;`, the name, `=` and the value for each parameter and writes no `;` at the end.
- Repeated parameter. RFC 9110 has no rule for a repeated parameter. The parser of WHATWG MIME Sniffing 4.4 keeps the first value of a repeated name, so the map that the serializer writes has each name once. Two `boundary` or two `charset` parameters would let Tana and a proxy read different values.
- quoted-pair and obs-text. The serializer of WHATWG MIME Sniffing 4.5 writes a backslash before `"` and `\` in a value. A boundary and a charset label have neither byte. The readers return the bytes between the quotes with no unescaping.
- Limits. A boundary has at most 70 characters (RFC 2046 5.1.1). 256 bytes and 8 parameters are provisional.

## Wider than a browser sends

The serializer of WHATWG MIME Sniffing 4.5 writes the type and the subtype in lowercase and no space after `;` (`text/plain;charset=UTF-8`). Tana also accepts uppercase letters and `OWS` around `;`, as RFC 9110 8.3.1 shows in its examples (`Text/HTML;Charset="utf-8"`, `text/html; charset="utf-8"`). A script sets `Content-Type` to a String of its choice, and Chrome, curl, Node and Ruby send `multipart/form-data; boundary=...` with a space.

## Narrower than the WHATWG parser

"Parse a MIME type" of WHATWG MIME Sniffing 4.4 is the algorithm a browser runs on a response. The algorithm repairs input that Tana rejects: leading and trailing HTTP whitespace, a parameter with no `=` or with an empty value (skipped), text after a quoted value (dropped), a quoted-string with no closing quote, a backslash escape in a quoted-string, a repeated parameter (the first is kept), and an invalid parameter name or value (skipped).

## Charset

`utf8?` is true when the value has no `charset` parameter, or when the `charset` value is one of `unicode-1-1-utf-8`, `unicode11utf8`, `unicode20utf8`, `utf-8`, `utf8` and `x-unicode20utf8`, compared without case. The six labels are the row of UTF-8 in the table of WHATWG Encoding 4.2. "Get an encoding" of WHATWG Encoding 4.2 also removes leading and trailing ASCII whitespace from the label; `utf8?` does not, so `charset=" utf-8"` is not UTF-8 for Tana.

## Unverified

- The three rejections that captures do not settle: a `;` with no parameter after it, a repeated parameter, and a backslash in a quoted-string. No captured client sends one of the three, and the set of clients is small.
- Firefox, Safari, Go, Java, .NET, Python requests and httpx were not captured.
- Whether HAProxy or nginx changes a `content-type` value.
