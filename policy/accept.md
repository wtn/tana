# Accept policy

The rules of `Tana::FieldValue::Accept`. A `Tana::Error` from `parse` carries the rule id of one entry below. The parser takes the comma-joined value of the `accept` fields, as `Tana::Fields` returns it. The text of RFC 9110 was compared on 2026-12-03. The capture files are in `test/captures/` (curl 8.7.1, HAProxy 3.5.0, Chrome 158, recorded on 2026-12-03).

No server code calls the parser; an app creates one and passes `request["accept"]`. `Tana::Server::Session` answers a `Tana::Error` with this rule id that an app did not rescue: `:status 400` with the rule id as the body and `content-type: text/plain` while the response head is unsent, and `RST_STREAM` with `INTERNAL_ERROR` after the response head. Each such answer adds 1 to the counter `rejected.input`.

## What clients send

- curl 8.7.1 sends `*/*` (`curl-plain.txt`). Node fetch and Ruby net/http send `*/*`, Chrome fetch and XMLHttpRequest send `*/*`, and Python urllib sends no `accept` field (`node-forms.txt`, `ruby-forms.txt`, `chrome-forms.txt`, `python-forms.txt`).
- Chrome 158 sends `text/html,application/xhtml+xml,application/xml;q=0.9,image/jxl,image/avif,image/webp,image/apng,*/*;q=0.8,application/signed-exchange;v=b3;q=0.7` for a page and `image/jxl,image/avif,image/webp,image/apng,image/svg+xml,image/*,*/*;q=0.8` for an image (`chrome-plain.txt`, through HAProxy). The page value has a media type parameter (`v=b3`) before `q`, no space after a comma, and qvalues with one digit.

## Rules of RFC 9110 as written

| Rule id | Section | Condition | Response |
|---|---|---|---|
| `ACCEPT-SYNTAX` | RFC 9110 12.5.1, 5.6.6, 5.6.2 | A list element is not `*/*`, `type/*` or `type/subtype` followed by `*( OWS ";" OWS parameter )`. `*/subtype` and a `*` inside a longer type or subtype are in this rule. SP or HTAB next to `=` or `/` is in this rule. | 400 |
| `ACCEPT-QVALUE` | RFC 9110 12.4.2 | The value of a `q` parameter is not `( "0" [ "." 0*3DIGIT ] ) / ( "1" [ "." 0*3("0") ] )`. The name `q` is compared without case. | 400 |

A `q` parameter is the weight wherever it stands among the parameters (RFC 9110 12.5.1: "Recipients SHOULD process any parameter named "q" as weight, regardless of parameter ordering"). A media range with no `q` has the weight 1. `quality` and `quality_of` return the weight in thousandths, 0 to 1000, so `q=0.9` is 900.

`quality_of` applies the precedence of RFC 9110 12.5.1: `type/subtype` before `type/*` before `*/*`. With two matching ranges of the same precedence the first wins. Types are compared without case.

## Narrower than RFC 9110

| Rule id | Section narrowed | Condition | Response |
|---|---|---|---|
| `ACCEPT-EMPTY-ELEMENT` | RFC 9110 5.6.1.2, 12.5.1 | The value is empty or has an empty list element (`a/b,,c/d`, a leading comma, a trailing comma). | 400 |
| `ACCEPT-QVALUE` | RFC 9110 12.5.1 | A media range has two `q` parameters. | 400 |
| `ACCEPT-QUOTED-STRING` | RFC 9110 5.6.4 | A quoted-string has no closing quote, a backslash, a byte in 0x80-0xff, or a byte in 0x00-0x08, 0x0a-0x1f or 0x7f. | 400 |
| `ACCEPT-SYNTAX` | RFC 9110 5.6.6 | A `;` has no parameter after it (`text/html;`). | 400 |
| `ACCEPT-LENGTH` | none (Tana limit) | The joined value is longer than 1024 bytes. | 400 |
| `ACCEPT-ELEMENTS` | none (Tana limit) | The joined value has more than 32 media ranges. | 400 |

The narrowings and the evidence for each:

- Empty list elements. RFC 9110 5.6.1.2 says a recipient must parse and ignore a reasonable number of empty list elements, and Tana accepts zero. RFC 9110 12.5.1 defines `Accept = #( media-range [ weight ] )`, which permits an empty value. The captured values have no empty element.
- quoted-pair and obs-text in a quoted-string. The captured values have no quoted-string.
- Limits. The longest captured value has 146 bytes and 9 media ranges. 1024 bytes and 32 media ranges are provisional.

## Choices

- A media range with a parameter other than `q` (`text/plain;format=flowed`, `application/signed-exchange;v=b3`) matches no type in `quality_of`, which takes a type with no parameters. In the example table of RFC 9110 12.5.1, `text/plain` gets the weight of `text/plain;q=0.7` and not the weight of `text/plain;format=flowed`. The parameter names and values are checked and not stored.
- `best` returns the offered type with the highest weight, and the first of two offered types with the same weight. `best` returns nil when the weight of each offered type is 0, and the 406 response is the choice of the app.
- An absent `accept` field is not a value of the parser. RFC 9110 12.4.1 says a request without the field "implies that the sender has no preference on that dimension of negotiation", and the caller treats an absent field as `*/*`.

## Unverified

- WHATWG Fetch was not read for the `Accept` values a browser sets by request destination. Firefox and Safari values were not captured.
- Whether a current client sends an empty `accept` value, an empty list element or a qvalue outside the grammar (`q=1.5`, `q=.5`, four digits). No captured client does, and the set of clients is small. The 400 for an empty list element narrows RFC 9110 5.6.1.2 and stays unverified.
- Whether HAProxy or nginx changes an `accept` value. `curl-repeat.txt`, `haproxy-repeat.txt` and `nginx-repeat.txt` show two `accept` fields arriving as two fields.
- `Accept-Encoding`, `Accept-Language` and `Accept-Charset` have no parser.
