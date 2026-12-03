# Accept policy

This document covers the rules of `Tana::FieldValue::Accept`, compared against RFC 9110. When `parse` raises a `Tana::Error`, the error carries one of the rule ids listed below. The parser takes the comma-joined value of the `accept` fields as returned by `Tana::Fields`. Capture files in `test/captures/` were recorded using curl 8, HAProxy 3, and Chrome 158.

Tana's server code does not call this parser directly. Instead, an application creates a parser and passes `request["accept"]`. If the application does not rescue a `Tana::Error` carrying one of these rule ids, `Tana::Server::Session` responds with `:status 400`, `content-type: text/plain`, and the rule id as the body (when the response head has not been sent yet). If the response head has already been sent, the server sends `RST_STREAM` with `INTERNAL_ERROR`. Each such rejection increments the `rejected.input` counter by 1.

## What clients send

* curl, Node fetch, Ruby `net/http`, and Chrome `fetch` and `XMLHttpRequest` send `*/*` (`curl-plain.txt`, `node-forms.txt`, `ruby-forms.txt`, `chrome-forms.txt`). Python `urllib` does not send an `accept` field (`python-forms.txt`).
* Chrome sends `text/html,application/xhtml+xml,application/xml;q=0.9,image/jxl,image/avif,image/webp,image/apng,*/*;q=0.8,application/signed-exchange;v=b3;q=0.7` for a page navigation, and `image/jxl,image/avif,image/webp,image/apng,image/svg+xml,image/*,*/*;q=0.8` for an image (`chrome-plain.txt`, through HAProxy). The page header includes a media type parameter (`v=b3`) before `q`, no spaces after commas, and single-digit qvalues.

## Rules of RFC 9110 as written

| Rule id | Section | Condition | Response |
|---|---|---|---|
| `ACCEPT-SYNTAX` | RFC 9110 12.5.1, 5.6.6, 5.6.2 | A list element is not `*/*`, `type/*`, or `type/subtype` followed by `*( OWS ";" OWS parameter )`. This includes `*/subtype`, a `*` inside a longer type or subtype, and SP or HTAB adjacent to `=` or `/`. | 400 |
| `ACCEPT-QVALUE` | RFC 9110 12.4.2 | A `q` parameter's value does not match `( "0" [ "." 0*3DIGIT ] ) / ( "1" [ "." 0*3("0") ] )`. The parameter name `q` is compared case-insensitively. | 400 |

Any `q` parameter is treated as the weight regardless of its position among other parameters (per RFC 9110 12.5.1, recipients should process any `q` parameter as weight regardless of ordering). A media range without a `q` parameter has a weight of 1. `quality` and `quality_of` return weights in thousandths from 0 to 1000, so `q=0.9` becomes 900.

`quality_of` follows the precedence rules in RFC 9110 12.5.1: `type/subtype` beats `type/*`, which beats `*/*`. When two matching ranges have the same precedence, the first one wins. Media types are compared case-insensitively.

## Narrower than RFC 9110

| Rule id | Section narrowed | Condition | Response |
|---|---|---|---|
| `ACCEPT-EMPTY-ELEMENT` | RFC 9110 5.6.1.2, 12.5.1 | The value is empty or contains an empty list element (such as `a/b,,c/d`, a leading comma, or a trailing comma). | 400 |
| `ACCEPT-QVALUE` | RFC 9110 12.5.1 | A media range contains more than one `q` parameter. | 400 |
| `ACCEPT-QUOTED-STRING` | RFC 9110 5.6.4 | A quoted-string is missing a closing quote, contains a backslash, or contains a byte in `0x80-0xff`, `0x00-0x08`, `0x0a-0x1f`, or `0x7f`. | 400 |
| `ACCEPT-SYNTAX` | RFC 9110 5.6.6 | A `;` is not followed by a parameter (such as `text/html;`). | 400 |
| `ACCEPT-LENGTH` | none (Tana limit) | The joined value exceeds 1024 bytes. | 400 |
| `ACCEPT-ELEMENTS` | none (Tana limit) | The joined value contains more than 32 media ranges. | 400 |

The reasons and evidence for these narrowings are as follows:

* RFC 9110 5.6.1.2 states that recipients must parse and ignore a reasonable number of empty list elements, and RFC 9110 12.5.1 (`Accept = #( media-range [ weight ] )`) permits an empty value. However, none of the captured clients send empty elements, so Tana rejects them.
* None of the captured values contain quoted-strings, so quoted-pairs and obs-text are rejected.
* The longest captured header is 146 bytes with 9 media ranges. The limits of 1024 bytes and 32 media ranges are provisional.

## Choices

* A media range with a parameter other than `q` (such as `text/plain;format=flowed` or `application/signed-exchange;v=b3`) will not match any type passed to `quality_of`, because `quality_of` takes a plain type without parameters. In the example table of RFC 9110 12.5.1, `text/plain` gets the weight of `text/plain;q=0.7` and does not match `text/plain;format=flowed`. Parameter names and values are validated, then discarded.
* `best` returns the offered type with the highest weight, or the first one in the event of a tie. If every offered type has a weight of 0, `best` returns `nil`, leaving it up to the application to send a 406 response if appropriate.
* An absent `accept` header is not passed to the parser. RFC 9110 12.4.1 states that omitting the field implies the sender has no preference, so callers treat an absent field as `*/*`.

## Unverified

* WHATWG Fetch has not been reviewed for the `Accept` values that browsers set by request destination, and Firefox and Safari values have not been captured.
* Because the set of captured clients is small, it is unverified whether any current client sends an empty `accept` header, an empty list element, or an out-of-grammar qvalue (such as `q=1.5`, `q=.5`, or four decimal digits). Returning 400 for an empty list element narrows RFC 9110 5.6.1.2 and remains unverified.
* It is unverified whether HAProxy or nginx modifies `accept` header values. However, `curl-repeat.txt`, `haproxy-repeat.txt`, and `nginx-repeat.txt` show that two `accept` fields arrive as two separate fields.
* Compression, sidecar selection and the asset cache share a separate `Accept-Encoding` parser. Tana does not parse `Accept-Language` or `Accept-Charset`.
