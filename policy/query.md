# Query policy

The rules of `Tana::Query` and `Tana::Percent`. A `Tana::Error` from `Tana::Query.parse` carries the rule id of one entry below. `Tana::Query.parse` takes the part of `:path` after the first `?`, and `Tana::Query.parse_form` takes an `application/x-www-form-urlencoded` body. The two methods differ in the limits and in the rule ids of the limits. The text of the WHATWG URL standard was compared on 2026-12-03, in the commit snapshot 4f461b81a748443b235840599cea6290df40329a (last updated 19 November 2026).

`Tana::Request#query_params` parses the query of `:path`, and `Tana::Request#form` parses an `application/x-www-form-urlencoded` body with `parse_form`. Both run when the app calls them. `Tana::Server::Session` answers a `Tana::Error` with this rule id that an app did not rescue: `:status 400` with the rule id as the body and `content-type: text/plain` while the response head is unsent, and `RST_STREAM` with `INTERNAL_ERROR` after the response head. Each such answer adds 1 to the counter `rejected.input`.

## Rules of WHATWG URL as written

`Tana::Query.parse` and `Tana::Query.parse_form` follow the steps of the `application/x-www-form-urlencoded` parser (WHATWG URL 5.1) and of percent-decode (WHATWG URL 1.3). None of the steps below raises.

| Step | Section | Behavior |
|---|---|---|
| Split | WHATWG URL 5.1 | The input is split on `&`. An empty sequence is skipped (`&&a=1&&` has one pair). `;` is not a separator. |
| Name and value | WHATWG URL 5.1 | A sequence is split at its first `=`. A sequence with no `=` is a name with an empty value. `=v` has an empty name. |
| Plus | WHATWG URL 5.1 | `+` in a name or a value becomes a space, before percent-decoding. |
| Percent-decode | WHATWG URL 1.3 | `%` and two hex digits, in upper or lower case, are one byte. A `%` that two hex digits do not follow stays as it is. |
| Byte order mark | WHATWG URL 5.1 ("UTF-8 decode without BOM") | A leading U+FEFF in a name or a value is kept. |

Evidence that clients send a `%` with no hex digits: the query state of the URL parser (WHATWG URL 4.4) reports "invalid-URL-unit validation error" for such a `%` and appends it to the query, and the error table of WHATWG URL 1.1 marks invalid-URL-unit as no failure. A URL typed with `?q=100%` is therefore sent with the `%` as typed. The serializer (WHATWG URL 5.2) writes `%25` for a `%` in form data, because `%` is in the `application/x-www-form-urlencoded` percent-encode set.

## Captures

The forms captures are `chrome-forms.txt` (Chrome 158 headless, through HAProxy), `curl-forms.txt` (curl 8.7.1), `node-forms.txt` (Node 26.14.0 fetch), `python-forms.txt` (Python 3.15 urllib) and `ruby-forms.txt` (Ruby net/http), recorded on 2026-12-03 and asserted in `test/test_form_captures.rb`.

- A `%` with no two hex digits after it arrives as written: Chrome sends `/browser/fetch-get?q=100%&x=caf%C3%A9%20au%20lait&y=%zz` for `fetch("/browser/fetch-get?q=100%&x=café au lait&y=%zz")`, Node sends `pct=100%`, and curl sends `q=100%&x=café&y=%zz` with the two bytes of `é` raw. HAProxy forwards the Chrome and Node targets unchanged.
- A form: Chrome, Node, Python and Ruby send `q=caf%C3%A9+au+lait&tags%5B%5D=a%26b&pct=100%25` in a GET target and in a POST body. curl `--data-urlencode` sends `tags[]` with raw brackets, and lowercase hex in a GET target (`caf%c3%a9`).
- Chrome sends a line break of a textarea as `%0D%0A`.
- In a URL passed to `fetch`, Chrome and Node write a space as `%20` and leave `[` and `]` raw.

## Narrower than WHATWG URL

| Rule id | Section narrowed | Condition | Response |
|---|---|---|---|
| `QUERY-UTF8` | WHATWG URL 5.1 | A name or a value is not UTF-8 after percent-decoding. | 400 |
| `QUERY-LENGTH` | none (Tana limit) | The query string is longer than 16384 bytes. | 400 |
| `QUERY-PAIRS` | none (Tana limit) | The query string has more than 512 pairs. Empty sequences are not counted. | 400 |
| `QUERY-FORM-LENGTH` | none (Tana limit) | The form body is longer than the `max_length` argument of `parse_form`, 1048576 bytes by default. | 400 |
| `QUERY-FORM-PAIRS` | none (Tana limit) | The form body has more than 4096 pairs. Empty sequences are not counted. | 400 |

The narrowings and the evidence for each:

- UTF-8. The parser of WHATWG URL 5.1 runs "UTF-8 decode without BOM", which does not fail on a byte sequence that is not UTF-8. The serializer (WHATWG URL 5.2) percent-encodes the UTF-8 bytes of a name and a value, and the query state (WHATWG URL 4.4) percent-encodes the UTF-8 bytes of a code point above U+007E, so form data and typed text arrive as UTF-8. A query with an escape such as `%FF` written by hand is passed on by the query state unchanged and gets a 400 from Tana. Version 1 of Tana supports UTF-8 only.
- Limits. The four numbers are provisional. 16384 bytes and 512 pairs for a query string are the limits of boxcar. The default of 1048576 bytes for a form body is the default of `Tana::Server::Config#body_buffer_limit`, the size up to which the server holds a request body in memory, and the caller passes the configured value. 4096 pairs is the default `params_limit` of Rack (`PARAMS_LIMIT` in `lib/rack/query_parser.rb` of rack 3.2.9).

## Choices

- `Tana::Query#[]` returns the value of the first pair with the name, as `get(name)` of `URLSearchParams` does (WHATWG URL 6.2). `Tana::Query#values` returns the values in order, as `getAll(name)` does.
- Names are compared after decoding, byte for byte, with no case folding.
- `Tana::Query` has no nested names. `tags[]=a` is a pair with the name `tags[]`. The bracket convention of Rack and Rails is not part of WHATWG URL.
- `Tana::Percent.decode` returns a String tagged UTF-8 and does not check the bytes. `Tana::Query.parse` checks each name and value.
- A percent-decoded NUL (`%00`) and other control characters are valid UTF-8 and pass.

## Unverified

- Raw bytes that no browser sends in a query: the query percent-encode set (WHATWG URL 1.3) has the C0 controls, the code points above U+007E, SP, `"`, `#`, `<` and `>`, so a browser sends each of those as an escape. `Tana::Query` accepts those bytes raw when the name and the value are UTF-8. Whether `:path` with such a byte reaches the app is a rule of `Tana::HTTP2::RequestFields`, and that rule is not written. curl sends the raw UTF-8 bytes of `é` in a target (`curl-forms.txt`). What HAProxy and nginx do with a raw control byte or a raw space in a request target is not captured.
- What nginx does with a `%` that two hex digits do not follow in the query of a request target. HAProxy forwards the `%` (`chrome-forms.txt`, `node-forms.txt`).
- Firefox and Safari were not captured. `ruby test/captures/tool/capture.rb firefox forms` and `safari forms` record a browser that a person opens.
- Whether a current client sends a form body or a query that is not UTF-8. WHATWG URL 5.1 notes that a legacy server "might have to support encodings other than UTF-8" and a `_charset` name; Tana does neither.
- The four limits have no measurement behind them.
- The web-platform-tests data for `url/urlencoded-parser` was not run against `Tana::Query`.
