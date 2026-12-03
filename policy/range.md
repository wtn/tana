# Range policy

The rules of `Tana::FieldValue::Range`. A `Tana::Error` from `parse` carries the rule id of one entry below. The text of RFC 9110 and of WHATWG Fetch (commit snapshot d6b1dec85d149401525a3b0f16fe1022a8733218, last updated 30 November 2026) was compared on 2026-12-03.

`parse` returns `BYTES` for a value with one byte range and `IGNORED` for a value that the server treats as absent, so the response is the 200 response with the whole representation. No server code calls the parser; an app creates one and passes `request["range"]`. `Tana::Server::Session` answers a `Tana::Error` with this rule id that an app did not rescue: `:status 400` with the rule id as the body and `content-type: text/plain` while the response head is unsent, and `RST_STREAM` with `INTERNAL_ERROR` after the response head. Each such answer adds 1 to the counter `rejected.input`.

## What a browser sends

"Add a range header" of WHATWG Fetch writes `bytes=`, the first position, `-`, and the last position when one is given: `bytes=0-` or `bytes=0-499`. "Parse a single range header value" of WHATWG Fetch also reads `bytes=-500` and says the single-range form "is the most common form used by user agents when requesting media or resuming downloads".

## Captures

The forms captures are `chrome-forms.txt` (Chrome 158 headless, through HAProxy), `curl-forms.txt` (curl 8.7.1), `node-forms.txt` (Node 26.14.0 fetch), `python-forms.txt` (Python 3.15 urllib) and `ruby-forms.txt` (Ruby net/http), recorded on 2026-12-03 and asserted in `test/test_form_captures.rb`.

- Chrome 158 and Firefox 161.0.1 send `bytes=0-` for a `video` element. Safari 27.2 sends two requests, `bytes=0-1` and then `bytes=0-1445` (`safari-forms.txt`, 2026-12-04); why the last position is 1445 was not looked into.
- curl sends `bytes=0-99` for `-r 0-99`, `bytes=-500` for `-r -500`, `bytes=100-` for `-C 100`, and `bytes=0-0,-1` for `-r 0-0,-1`, which `parse` reports as `IGNORED`.
- A `range` header set by hand in fetch (Chrome, Node) and `Net::HTTP::Get#range=` in Ruby arrive as `bytes=0-99`. HAProxy forwards the field unchanged.

## Rules of RFC 9110 as written

| Rule id | Section | Condition | Response |
|---|---|---|---|
| `RANGE-SYNTAX` | RFC 9110 14.1, 14.1.1, 14.2 | The value is not `range-unit "=" range-set`. For the `bytes` unit, a range-spec is not `first-pos "-" [ last-pos ]` or `"-" suffix-length`. For another unit, a range-spec has a byte outside 0x21-0x2B and 0x2D-0x7E. | 400 |
| `RANGE-INVALID` | RFC 9110 14.1.1 | A `last-pos` is less than its `first-pos`. | 400 |

RFC 9110 14.2 says a server "MAY ignore or reject" a Range field with an invalid ranges-specifier. Tana rejects.

The unit name `bytes` is compared without case (RFC 9110 14.1: "All range unit names are case-insensitive").

## Ignored values

| Value | Section | Behavior |
|---|---|---|
| Another range unit (`items=0-5`) | RFC 9110 14.2: "An origin server MUST ignore a Range header field that contains a range unit it does not understand." | `parse` returns `IGNORED`. |
| More than one byte range (`bytes=0-0,-1`) | RFC 9110 14.2: "A server MAY ignore the Range header field." RFC 9110 17.15 names multiple range requests as a denial-of-service risk. | `parse` checks the syntax of each range-spec and returns `IGNORED`. Tana has no `multipart/byteranges` response. |

## Narrower than RFC 9110

| Rule id | Section narrowed | Condition | Response |
|---|---|---|---|
| `RANGE-LENGTH` | none (Tana limit) | The value is longer than 256 bytes. | 400 |
| `RANGE-POSITION` | RFC 9110 14.1.1 (`1*DIGIT`) | A number has more than 18 digits after its leading zeros. | 400 |

- Whitespace. `parse` accepts SP and HTAB around the comma between two range-specs and nowhere else. RFC 9110 14.1.2 has the example `bytes= 0-999, 4500-5499, -1000` with a space after `=`; the grammar of RFC 9110 14.1.1 and the list rule of RFC 9110 5.6.1.2 (`[ element ] *( OWS "," OWS [ element ] )`) have no whitespace before the first element, and Tana answers `RANGE-SYNTAX`. "Parse a single range header value" of WHATWG Fetch has an `allowWhitespace` mode for spaces around `=` and `-`; "add a range header" writes none.
- Empty list elements (`bytes=0-1,,2-3`, a trailing comma) get `RANGE-SYNTAX`, where RFC 9110 5.6.1.2 says a recipient accepts a reasonable number.
- 18 digits keep a position below 2^63. 256 bytes is provisional.

## Satisfiable ranges

`satisfiable?(size)`, `offset(size)` and `length(size)` apply RFC 9110 14.1.2 to a representation of `size` bytes: an int-range is satisfiable when `first-pos` is less than `size`, and a `last-pos` at or past the end is replaced by `size - 1`. A suffix-range is satisfiable when `suffix-length` is not zero, and a `suffix-length` above `size` selects the whole representation. The 416 response for an unsatisfiable range is the choice of the app or of the code that sends a file.

## Unverified

- Firefox and Safari media requests and a resumed download in a browser were not captured.
- Which current clients send more than one byte range. From memory and not checked: PDF viewers have sent multi-range requests.
- Whether nginx changes or drops a `range` field on the way to the backend.
- `If-Range` is not parsed.
- The 400 for `bytes= 0-1`, against a client that sends the space.
