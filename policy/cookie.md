# Cookie policy

The rules of `Tana::Cookie`. `Tana::Cookie.parse` takes the value of the `cookie` field, or the values of several `cookie` fields joined with `; ` as `Tana::Fields` returns them (RFC 9113 8.2.3). The text of draft-ietf-httpbis-rfc6265bis-22 (December 2025, in the RFC Editor queue on 2026-12-03) was compared on 2026-12-03. The capture files are in `test/captures/` (curl 8.7.1, HAProxy 3.5.0, nginx 1.31.10).

`Tana::Cookie.parse` does not raise. A pair under a rule below is skipped, and `Tana::Cookie#skipped` is the number of skipped pairs. A `cookie` field can hold a pair that a sibling subdomain or a plain-HTTP response for the same host set, so a 400 for one pair would let a third party lock a user out of the site.

`Tana::Request#cookies` parses the joined `cookie` fields when the app calls it. The server adds 1 to the counter `cookie.skipped` for a request whose cookies the app read and that had a skipped pair.

## What a user agent sends

rfc6265bis 5.8.3 step 6 writes the cookie-string: the name and `=` when the name is not empty, the value when the value is not empty, and `; ` between two cookies. rfc6265bis 5.6 and 5.7 decide which names and values a user agent stores:

- 5.6 step 4 removes leading and trailing WSP from the name and the value, and keeps WSP inside.
- 5.6 step 5 and 5.7 step 4 ignore a cookie whose name and value together are more than 4096 octets.
- 5.7 step 3 ignores a cookie whose name or value has a byte in %x00-08, %x0A-1F or %x7F.
- 5.7 step 2 ignores a cookie whose name and value are both empty.
- 5.6 step 3 gives a Set-Cookie string with no `=` an empty name. A name is otherwise the text before the first `=`, so a stored name has no `=` and no `;`, and a stored value has no `;`.

The grammar of rfc6265bis 4.1.1 (`cookie-name = token`, `cookie-value` of `cookie-octet`) binds the server that sets the cookie. The algorithm of 5.6 accepts more, as the first note of 5.6 says, so a user agent sends names and values with spaces, quotes, commas, backslashes and bytes above 0x7F.

## Captures

The forms captures are `chrome-forms.txt` (Chrome 158 headless, through HAProxy), `curl-forms.txt` (curl 8.7.1), `node-forms.txt` (Node 26.14.0 fetch), `python-forms.txt` (Python 3.15 urllib) and `ruby-forms.txt` (Ruby net/http), recorded on 2026-12-03 and asserted in `test/test_form_captures.rb`.

The test page sets six cookies with `document.cookie`, and Chrome 158 sends `plain=1; quoted="a b"; utf8=café; eq=a=b==; nameless-value; empty=` on each later request, with `é` as the UTF-8 bytes 0xC3 0xA9:

- A cookie with an empty name is sent as the value alone (`nameless-value`), as rfc6265bis 5.8.3 step 6 says. `Tana::Cookie` skips the piece and counts 1.
- A quoted value is sent with the quotes and with the space inside.
- A cookie with an empty value is sent as `empty=`.
- A non-ASCII value is sent as UTF-8.

`safari-forms.txt` (Safari 27.2) and `firefox-forms.txt` (Firefox 161.0.1 headless), recorded on 2026-12-04 through HAProxy with the same page:

- Firefox sends `plain=1; quoted="a b"; utf8=café; eq=a=b==; nameless-value=; empty=`: the cookie that the page set as `nameless-value` with no `=` arrives as a name with an empty value, and `Tana::Cookie` reads the pair `nameless-value` with the value `""` and skips nothing.
- Safari sends `empty=; eq=a=b==; plain=1; quoted="a b"; utf8=café`: the five other cookies in the order of their names, and no piece for the cookie set with no `=`.
- Both send the quoted value with its quotes, the empty value as `empty=`, and the non-ASCII value as UTF-8, as Chrome does.

curl `-b`, and a `cookie` header set by hand in Node, Python and Ruby, arrive as written (`sid=31d4d96e; theme="dark"`).

## Parsing

| Step | Behavior |
|---|---|
| Split | The value is split on `;`. No other byte separates pairs; a comma is part of a value. |
| Strip | SP and HTAB are removed from both ends of a piece, and from both ends of the name and of the value: ` a = 1 ` is the name `a` and the value `1`. SP and HTAB inside a name or a value are kept: `a=x y` has the value `x y`. rfc6265bis 5.6 step 4 does the same strip when a user agent stores a cookie. |
| Empty piece | A piece that is empty after the strip is ignored and is not counted (`a=1; ; b=2;`). |
| Name and value | A piece is split at the first `=`. The value may be empty and may have `=`. |
| Quotes | A double quote is a byte of the value: `a="1"` has the 3-byte value `"1"`. rfc6265bis 5.6 has no step that removes quotes, so a user agent stores and sends the quotes. |
| Bytes | The name and the value are byte ranges of the input, returned as UTF-8 Strings. There is no percent-decoding. `$Version=1` is a pair with the name `$Version`. |
| Lookup | `Tana::Cookie#[]` returns the value of the first pair with the name. Names are compared byte for byte. |

## Skipped pairs

| Condition | Section | Why a user agent does not send the pair |
|---|---|---|
| A piece has no `=`. | rfc6265bis 5.8.3 step 6 | The piece is the value of a cookie with an empty name. rfc6265bis 4.1.1 says a server must not produce a nameless cookie. |
| The name is empty (`=1`). | rfc6265bis 5.8.3 step 6 | A cookie with an empty name is written with no `=`. |
| The piece has a byte in 0x00-0x08, 0x0A-0x1F or 0x7F. | rfc6265bis 5.7 step 3 | A user agent does not store the cookie. |
| The name and the value together are longer than 4096 bytes. | rfc6265bis 5.6 step 5 | A user agent does not store the cookie. |
| The name or the value is not UTF-8. | none (Tana rule, narrower than rfc6265bis) | See below. |
| The value has more than 256 pairs; the pairs after the first 256 are skipped. | none (Tana limit) | rfc6265bis 6.1 asks a user agent for at least 50 cookies per domain and names no maximum. |

The UTF-8 rule is a narrowing. rfc6265bis 5.6 and 5.7 let a user agent store a name or a value with bytes above 0x7F in no particular encoding, and a note in rfc6265bis section 3 says the octets of a cookie are processed as US-ASCII characters. Tana skips a pair that is not UTF-8 so that the text an app gets from Tana is UTF-8. A third party that plants such a pair loses the planted pair and no other pair.

`Tana::Cookie` is wider than rfc6265bis 4.2.1 (`cookie-pair *( ";" SP cookie-pair )`) in these points: a `;` with no SP or with HTAB after it, SP and HTAB around `=`, an empty piece, and a name that is not a token. The `curl-cookies.txt`, `haproxy-cookies.txt` and `nginx-cookies.txt` captures have the pairs `a=1`, `b=2`, `c=3` as three fields from an HTTP/1.1 client and as one field `a=1; b=2; c=3` from an HTTP/2 client.

## Choices

- A piece with no `=` is skipped. The alternative is a pair with an empty name, which is how a user agent reads a Set-Cookie string with no `=`. An app has no use for a cookie that it looks up with the name `""`.
- The first pair with a name wins. rfc6265bis 5.8.3 step 4 says a user agent should list a cookie with a longer path first, and rfc6265bis 4.2.2 says a server should not rely on the order.
- A skipped pair does not hide a later pair with the same name: in `sid; sid=good` the lookup of `sid` returns `good`.
- The 22004-byte cookie of `curl-cookies.txt` and `nginx-cookies.txt` is skipped by the 4096-byte rule. HAProxy does not forward the request.

## Unverified

- The web-platform-tests in `cookies/` were not read or run. They test the Set-Cookie parser of a browser for the most part.
- Whether Safari stores the cookie set with no `=` and leaves it out of the request, or does not store it. The capture shows only that Safari does not send it.
- The limit of 256 pairs. From memory and not checked: Chrome stores up to 180 cookies per domain.
- A cookie set by a `Set-Cookie` field with bytes that are not UTF-8 was not captured.
