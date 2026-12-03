# Cookie policy

`Tana::Cookie.parse` parses a `cookie` header (or multiple `cookie` headers joined with `; ` by `Tana::Fields` per RFC 9113 8.2.3) against RFC 6265bis. Captures in `test/captures/` use curl 8, HAProxy 3, and nginx 1.31.

`Tana::Cookie.parse` never raises on malformed input. Instead, invalid pairs are skipped and counted in `Tana::Cookie#skipped` (incrementing `cookie.skipped` by 1 on the server when `Tana::Request#cookies` encounters skipped pairs). Because sibling subdomains or plain HTTP responses can plant cookies on the same host, rejecting the whole request with `400` would let a third party lock users out.

## What user agents send

Under RFC 6265bis 5.6–5.8, browsers format `cookie-string` as `name=value` (or just `value` when nameless) joined by `; `, after trimming outer whitespace, preserving internal whitespace, and dropping cookies that are empty on both sides, exceed 4,096 bytes combined, or contain control bytes (`0x00-08`, `0x0A-1F`, `0x7F`). Because browser storage rules are wider than the `Set-Cookie` token grammar (4.1.1), sent cookies may contain spaces, quotes, commas, backslashes, and bytes above `0x7F`.

## Captures

Asserted in `test/test_form_captures.rb` across Chrome 158, Safari 27, Firefox 161 (all via HAProxy 3), curl 8, Node 26, Python 3.15, and Ruby `net/http`:

* Setting six cookies via `document.cookie` produces:
  * **Chrome:** `plain=1; quoted="a b"; utf8=café; eq=a=b==; nameless-value; empty=` (`Tana::Cookie` skips `nameless-value` and records 1 skipped pair).
  * **Firefox:** `plain=1; quoted="a b"; utf8=café; eq=a=b==; nameless-value=; empty=` (`nameless-value` parses as `""` with 0 skipped).
  * **Safari:** `empty=; eq=a=b==; plain=1; quoted="a b"; utf8=café` (sorted alphabetically, omitting the nameless cookie).
* All three browsers preserve quotes, internal spaces, empty values (`empty=`), and raw UTF-8 bytes.
* Manual `cookie` headers from curl `-b`, Node, Python, and Ruby arrive verbatim.

## Parsing

| Step | Behavior |
|---|---|
| Split | Split on `;`, keeping commas inside values. |
| Strip | Trim outer SP and HTAB from each piece, name, and value (` a = 1 ` -> `a`, `1`), preserving internal whitespace (`a=x y` -> `x y`). |
| Empty pieces | Ignore empty segments (`a=1; ; b=2;`) without counting them as skipped. |
| Name and value | Split at the first `=`; values may be empty or contain `=`. |
| Quotes and bytes | Keep surrounding quotes (`a="1"` -> `"1"`), return UTF-8 strings without percent-decoding, and treat `$Version=1` as a normal pair. |
| Lookup | `Tana::Cookie#[]` returns the first byte-exact match, and skipped pairs never shadow later valid pairs (`sid; sid=good` -> `good`). |

## Skipped pairs

| Condition | Section | Rationale |
|---|---|---|
| Piece contains no `=` or has an empty name (`=1`). | RFC 6265bis 5.8.3 | Nameless cookies have no usable lookup key. |
| Contains `0x00-0x08`, `0x0A-0x1F`, or `0x7F`. | RFC 6265bis 5.7 | Browsers refuse to store control bytes. |
| Combined name and value exceed 4,096 bytes. | RFC 6265bis 5.6 | Browsers drop oversized cookies (skips the 22,004-byte cookie in `curl-cookies.txt` and `nginx-cookies.txt`; HAProxy rejects that request outright). |
| Name or value is invalid UTF-8. | Narrower than RFC 6265bis | Guarantees valid UTF-8 strings for applications without failing the whole request. |
| Pair starts past byte 32,768 of the header. | Tana limit | Remainder counts as one skipped pair. |
| More than 256 pairs in the header. | Tana limit | Pairs after the 256th are skipped. |

`Tana::Cookie` is wider than RFC 6265bis 4.2.1 (`cookie-pair *( ";" SP cookie-pair )`) by accepting missing spaces or HTAB after `;`, whitespace around `=`, empty segments, and non-token names.

## Unverified

* `web-platform-tests` cookie suites, non-UTF-8 `Set-Cookie` round-trips, whether Safari drops nameless cookies on storage versus send, and production sizing for the 256-pair limit have not been tested locally.
