# Cookie policy

This document covers the rules of `Tana::Cookie`, compared against RFC 6265bis. `Tana::Cookie.parse` takes the value of the `cookie` field, or multiple `cookie` fields joined with `; ` as returned by `Tana::Fields` (RFC 9113 8.2.3). Capture files in `test/captures/` were recorded using curl 8, HAProxy 3, and nginx 1.31.

`Tana::Cookie.parse` does not raise errors. Instead, any pair that violates the rules below is skipped, and `Tana::Cookie#skipped` tracks how many pairs were skipped. Because a `cookie` header can contain cookies set by a sibling subdomain or an insecure HTTP response for the same host, returning 400 on a single malformed pair would allow a third party to lock a user out of the site.

`Tana::Request#cookies` parses the joined `cookie` fields when called by the application. If the request had any skipped pairs, the server increments the `cookie.skipped` counter by 1.

## What user agents send

RFC 6265bis 5.8.3 step 6 formats the `cookie-string` by writing the name and `=` (when the name is non-empty), then the value (when non-empty), separating cookies with `; `. Sections 5.6 and 5.7 govern what user agents store:

* Section 5.6 step 4 trims leading and trailing whitespace (`WSP`) from names and values while preserving internal whitespace.
* Section 5.6 step 5 and 5.7 step 4 drop cookies whose combined name and value exceed 4096 octets.
* Section 5.7 step 3 drops cookies whose name or value contains a byte in `%x00-08`, `%x0A-1F`, or `%x7F`.
* Section 5.7 step 2 drops cookies where both the name and value are empty.
* Section 5.6 step 3 assigns an empty name to a `Set-Cookie` string without `=`. Otherwise, the name is everything before the first `=`, so stored names never contain `=` or `;`, and stored values never contain `;`.

Although the grammar in RFC 6265bis 4.1.1 (`cookie-name = token`, `cookie-value` of `cookie-octet`) constrains what servers should set, section 5.6 is more permissive when storing cookies. As a result, user agents can send names and values containing spaces, quotes, commas, backslashes, and bytes above `0x7F`.

## Captures

Form captures are stored in `chrome-forms.txt` (headless Chrome 158 through HAProxy 3), `safari-forms.txt` (Safari 27 through HAProxy), `firefox-forms.txt` (headless Firefox 161 through HAProxy), `curl-forms.txt` (curl 8), `node-forms.txt` (Node 26 fetch), `python-forms.txt` (Python 3.15 urllib), and `ruby-forms.txt` (Ruby `net/http`), and are asserted in `test/test_form_captures.rb`.

Using a test page that sets six cookies via `document.cookie`:

* Chrome sends `plain=1; quoted="a b"; utf8=café; eq=a=b==; nameless-value; empty=` on subsequent requests (with `é` encoded as UTF-8 bytes `0xC3 0xA9`). The nameless cookie is sent as just its value (`nameless-value`), per RFC 6265bis 5.8.3 step 6, so `Tana::Cookie` skips it and records 1 skipped pair.
* Firefox sends `plain=1; quoted="a b"; utf8=café; eq=a=b==; nameless-value=; empty=`. Because Firefox turns the cookie set without `=` into a name with an empty value, `Tana::Cookie` reads `nameless-value` as `""` and skips nothing.
* Safari sends `empty=; eq=a=b==; plain=1; quoted="a b"; utf8=café`, sorting the five cookies alphabetically and omitting the nameless cookie altogether.
* All three browsers preserve surrounding quotes and internal spaces on quoted values, send empty values with a trailing `=`, and send non-ASCII values as UTF-8.
* curl `-b` and manually set `cookie` headers in Node, Python, and Ruby arrive as written (such as `sid=31d4d96e; theme="dark"`).

## Parsing

| Step | Behavior |
|---|---|
| Split | The header is split on `;`. Commas are kept as part of the value. |
| Strip | SP and HTAB are trimmed from both ends of each piece, as well as both ends of the name and value (so ` a = 1 ` yields name `a` and value `1`). Internal SP and HTAB are preserved (`a=x y` yields value `x y`), matching RFC 6265bis 5.6 step 4. |
| Empty pieces | Pieces that are empty after trimming are ignored and not counted as skipped (for example, `a=1; ; b=2;`). |
| Name and value | Each piece is split at the first `=`. Values may be empty and may contain `=`. |
| Quotes | Double quotes are kept as part of the value (so `a="1"` yields the 3-byte value `"1"`), because RFC 6265bis 5.6 does not strip quotes when storing or sending cookies. |
| Bytes | Names and values are returned as UTF-8 Strings without percent-decoding. `$Version=1` is treated as an ordinary pair with the name `$Version`. |
| Lookup | `Tana::Cookie#[]` returns the value of the first pair matching the name, compared byte for byte. |

## Skipped pairs

| Condition | Section | Why user agents do not send this |
|---|---|---|
| A piece contains no `=`. | RFC 6265bis 5.8.3 step 6 | This represents a nameless cookie, which RFC 6265bis 4.1.1 says servers must not produce. |
| The name is empty (`=1`). | RFC 6265bis 5.8.3 step 6 | User agents serialize nameless cookies without an `=`. |
| The piece contains a byte in `0x00-0x08`, `0x0A-0x1F`, or `0x7F`. | RFC 6265bis 5.7 step 3 | User agents refuse to store cookies with these control bytes. |
| The combined name and value exceed 4096 bytes. | RFC 6265bis 5.6 step 5 | User agents refuse to store cookies above this size. |
| The name or value is not valid UTF-8. | none (narrower than RFC 6265bis) | See below. |
| The pair begins after the first 32,768 bytes of the value (the rest is counted as one skipped pair). | none (Tana limit) | Common proxies and servers refuse request headers of this size. |
| The header contains more than 256 pairs (pairs beyond the first 256 are skipped). | none (Tana limit) | RFC 6265bis 6.1 asks user agents for at least 50 cookies per domain without setting an upper bound. |

Requiring UTF-8 is narrower than RFC 6265bis. Sections 5.6 and 5.7 allow user agents to store arbitrary bytes above `0x7F` without a defined encoding, and section 3 notes that cookie octets are processed as US-ASCII. Tana skips non-UTF-8 pairs so that all text handed to applications is valid UTF-8, while ensuring that a bad cookie planted by a third party does not break other valid cookies on the request.

On the other hand, `Tana::Cookie` is wider than RFC 6265bis 4.2.1 (`cookie-pair *( ";" SP cookie-pair )`) in several ways: it accepts `;` without a following SP (or followed by HTAB), whitespace around `=`, empty pieces, and names that are not strict HTTP tokens. The `curl-cookies.txt`, `haproxy-cookies.txt`, and `nginx-cookies.txt` captures show `a=1`, `b=2`, and `c=3` arriving as three separate fields from HTTP/1.1 clients and as a single `a=1; b=2; c=3` field from HTTP/2 clients.

## Choices

* Pieces without `=` are skipped, since applications have no practical use for looking up a cookie under an empty name `""`.
* When duplicate cookie names appear, the first pair wins. RFC 6265bis 5.8.3 step 4 advises user agents to list more specific paths first, though section 4.2.2 warns servers not to rely on ordering.
* A skipped pair does not shadow a later valid pair with the same name: in `sid; sid=good`, looking up `sid` returns `good`.
* The 22004-byte cookie in `curl-cookies.txt` and `nginx-cookies.txt` is skipped by the 4096-byte limit. HAProxy does not forward that request.

## Unverified

* The web-platform-tests under `cookies/` were not read or run; most of those tests focus on browser `Set-Cookie` parsing.
* It is unverified whether Safari drops nameless cookies on storage or simply omits them when sending requests; the capture only shows that Safari does not send them.
* The 256-pair limit has not been benchmarked against real deployments (Chrome reportedly allows up to 180 cookies per domain, though this was not checked locally).
* Cookies set via `Set-Cookie` headers containing non-UTF-8 bytes were not captured.
