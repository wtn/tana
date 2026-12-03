# Query policy

`Tana::Query` and `Tana::Percent` parse URL query strings (`Tana::Query.parse`, invoked lazily by `Tana::Request#query_params`) and `application/x-www-form-urlencoded` bodies (`Tana::Query.parse_form`, invoked lazily by `Tana::Request#form`) against the WHATWG URL standard. Both share the same decoder and differ only in size limits. Unhandled `Tana::Error` exceptions increment `rejected.input` and return `400` with the rule id (or `RST_STREAM` with `INTERNAL_ERROR` after the response head).

## Rules of WHATWG URL as written

Following WHATWG URL 5.1 (`urlencoded` parser) and 1.3 (percent-decoding):

| Step | Section | Behavior |
|---|---|---|
| Split | WHATWG URL 5.1 | Split on `&` and skip empty segments (`&&a=1&&` yields one pair); `;` is not a delimiter. |
| Name and value | WHATWG URL 5.1 | Split at the first `=`; `k` yields `(k, "")` and `=v` yields `("", v)`. |
| Plus and `%` | WHATWG URL 5.1, 1.3 | Replace `+` with space, then decode `%HH` hex pairs; invalid `%` sequences remain literal `%` (matching typed URLs like `?q=100%` under WHATWG URL 4.4). |
| BOM and lookup | WHATWG URL 5.1, 6.2 | Preserve leading `U+FEFF`; `[]` returns the first byte-exact match and `values` returns all matches in order without case folding or Rack-style `tags[]` nesting. |

## Captures

Asserted in `test/test_form_captures.rb` across Chrome 158, curl 8, Node 26, Python 3.15, and Ruby `net/http`:

* Stray `%` sequences (`?q=100%&y=%zz`) arrive verbatim from Chrome `fetch`, Node `fetch`, and curl, and pass through HAProxy unchanged.
* Form submissions across Chrome, Node, Python, and Ruby serialize `q=caf%C3%A9+au+lait&tags%5B%5D=a%26b&pct=100%25` (with Chrome encoding textarea newlines as `%0D%0A`), whereas curl `--data-urlencode` leaves `[` and `]` unencoded.

## Narrower than WHATWG URL

| Rule id | Section narrowed | Condition | Response |
|---|---|---|---|
| `QUERY-UTF8` | WHATWG URL 5.1 | Decoded name or value is not valid UTF-8 (rejects raw invalid escapes like `%FF` instead of inserting `U+FFFD`; `%00` and ASCII controls are valid UTF-8 and pass). | 400 |
| `QUERY-LENGTH` | Tana limit | Query string exceeds 16,384 bytes. | 400 |
| `QUERY-PAIRS` | Tana limit | Query string contains more than 512 non-empty pairs. | 400 |
| `QUERY-FORM-LENGTH` | Tana limit | Form body exceeds `max_length` (default 1,048,576 bytes, matching `body_buffer_limit`). | 400 |
| `QUERY-FORM-PAIRS` | Tana limit | Form body contains more than 4,096 non-empty pairs (matching Rack 3.2 `PARAMS_LIMIT`). | 400 |

Note that `Tana::Percent.decode` tags output as UTF-8 without validating bytes, whereas `Tana::Query` performs UTF-8 validation. Over the wire, raw non-ASCII bytes in request targets (such as curl's unencoded `é` in `curl-forms.txt`) are rejected earlier by `REQUEST-PATH-FORM` ([request_fields.md](request_fields.md)).

## Unverified

* nginx handling of stray `%` escapes in query strings, legacy non-UTF-8 or `_charset_` forms (unsupported), `web-platform-tests` `urlencoded-parser` fixtures, and production sizing for the four provisional limits remain unverified.
