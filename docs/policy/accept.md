# Accept policy

`Tana::FieldValue::Accept` parses the comma-joined `accept` value from `Tana::Fields` against RFC 9110 and raises `Tana::Error` carrying one of the rule ids below. Captures in `test/captures/` were recorded with curl 8, HAProxy 3, and Chrome 158.

Tana does not invoke this parser automatically. Instead, applications create an instance and pass `request["accept"]`. If an application leaves a `Tana::Error` unhandled, `Tana::Server::Session` increments `rejected.input` and responds with `400` (`text/plain`, rule id as body), or sends `RST_STREAM` (`INTERNAL_ERROR`) if the response head was already sent.

## What clients send

* curl, Node `fetch`, Ruby `net/http`, and Chrome `fetch` and `XMLHttpRequest` send `*/*` (`curl-plain.txt`, `node-forms.txt`, `ruby-forms.txt`, `chrome-forms.txt`). Python `urllib` omits `accept` (`python-forms.txt`).
* Chrome sends `text/html,application/xhtml+xml,application/xml;q=0.9,image/jxl,image/avif,image/webp,image/apng,*/*;q=0.8,application/signed-exchange;v=b3;q=0.7` for page navigation and `image/jxl,image/avif,image/webp,image/apng,image/svg+xml,image/*,*/*;q=0.8` for images (`chrome-plain.txt` via HAProxy), placing media parameters (`v=b3`) before `q` with no spaces after commas.

## Rules of RFC 9110 as written

| Rule id | Section | Condition | Response |
|---|---|---|---|
| `ACCEPT-SYNTAX` | RFC 9110 12.5.1, 5.6.6, 5.6.2 | An element is not `*/*`, `type/*`, or `type/subtype` followed by `*( OWS ";" OWS parameter )`, including `*/subtype`, embedded `*`, or SP/HTAB adjacent to `=` or `/`. | 400 |
| `ACCEPT-QVALUE` | RFC 9110 12.4.2 | A `q` parameter (case-insensitive) does not match `( "0" [ "." 0*3DIGIT ] ) / ( "1" [ "." 0*3("0") ] )`. | 400 |

Per RFC 9110 12.5.1, any `q` parameter sets the range weight regardless of parameter order, and ranges without `q` default to weight `1`. `quality` and `quality_of` return integer weights in thousandths (`0` to `1000`, so `q=0.9` returns `900`).

`quality_of` applies RFC 9110 12.5.1 specificity (`type/subtype` over `type/*` over `*/*`, case-insensitively), breaking equal-specificity ties in favor of the first range.

## Narrower than RFC 9110

| Rule id | Section narrowed | Condition | Response |
|---|---|---|---|
| `ACCEPT-EMPTY-ELEMENT` | RFC 9110 5.6.1.2, 12.5.1 | The value is empty or contains an empty element (`a/b,,c/d`, leading comma, or trailing comma). | 400 |
| `ACCEPT-QVALUE` | RFC 9110 12.5.1 | A media range contains more than one `q` parameter. | 400 |
| `ACCEPT-QUOTED-STRING` | RFC 9110 5.6.4 | A quoted-string lacks a closing quote or contains `\`, `0x80-0xff`, `0x00-0x08`, `0x0a-0x1f`, or `0x7f`. | 400 |
| `ACCEPT-SYNTAX` | RFC 9110 5.6.6 | A `;` is not followed by a parameter (such as `text/html;`). | 400 |
| `ACCEPT-LENGTH` | Tana limit | The joined header exceeds 1,024 bytes. | 400 |
| `ACCEPT-ELEMENTS` | Tana limit | The joined header contains more than 32 media ranges. | 400 |

Although RFC 9110 5.6.1.2 and 12.5.1 permit empty headers and empty list elements, no captured client sends them, nor do any captures use quoted-strings. Consequently, Tana rejects empty elements, quoted-pairs, and `obs-text`. The longest captured header is 146 bytes with 9 ranges, so the 1,024-byte and 32-range caps are provisional.

## Choices

* Ranges carrying non-`q` parameters (such as `text/plain;format=flowed` or `application/signed-exchange;v=b3`) do not match plain types passed to `quality_of`, matching the precedence table in RFC 9110 12.5.1. Non-`q` parameters are syntax-checked and discarded.
* `best` returns the highest-weighted offered type (or the first on ties), returning `nil` if all offered types have weight `0` so the application can decide whether to return `406`.
* Absent `accept` headers are not passed to the parser. Callers treat an absent header as `*/*` (RFC 9110 12.4.1).

## Unverified

* WHATWG Fetch destination defaults and Firefox and Safari `Accept` headers have not been captured.
* Because the capture set is small, it is unverified whether deployed clients send empty `accept` headers, empty list elements, or out-of-grammar `q` values.
* Proxy rewrites of `accept` values are unverified, though `curl-repeat.txt`, `haproxy-repeat.txt`, and `nginx-repeat.txt` confirm that duplicate `accept` headers arrive as separate fields.
* Compression, sidecar selection, and the asset cache use a separate `Accept-Encoding` parser. Tana does not parse `Accept-Language` or `Accept-Charset`.
