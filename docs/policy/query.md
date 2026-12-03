# Query policy

This document covers the rules of `Tana::Query` and `Tana::Percent`, compared against the WHATWG URL standard. When `Tana::Query.parse` or `Tana::Query.parse_form` raises a `Tana::Error`, it carries one of the rule ids below. `Tana::Query.parse` takes the portion of `:path` after the first `?`, while `Tana::Query.parse_form` takes an `application/x-www-form-urlencoded` request body. The two methods share the same parsing rules and differ only in their size limits and limit rule ids.

`Tana::Request#query_params` parses the query string of `:path`, and `Tana::Request#form` parses an `application/x-www-form-urlencoded` body via `parse_form`. Both run lazily when called by the application. If the application does not rescue a `Tana::Error` from these parsers, `Tana::Server::Session` responds with `:status 400`, `content-type: text/plain`, and the rule id as the body (when the response head has not been sent yet). If the response head has already been sent, the server sends `RST_STREAM` with `INTERNAL_ERROR`. Each such rejection increments `rejected.input` by 1.

## Rules of WHATWG URL as written

Both `Tana::Query.parse` and `Tana::Query.parse_form` follow the `application/x-www-form-urlencoded` parser (WHATWG URL 5.1) and percent-decode algorithm (WHATWG URL 1.3). None of the steps below raise errors.

| Step | Section | Behavior |
|---|---|---|
| Split | WHATWG URL 5.1 | The input is split on `&`. Empty segments are skipped (so `&&a=1&&` produces one pair). `;` is not treated as a separator. |
| Name and value | WHATWG URL 5.1 | Each segment is split at its first `=`. A segment without `=` becomes a name with an empty value, and `=v` becomes an empty name with value `v`. |
| Plus | WHATWG URL 5.1 | `+` in a name or value is converted to a space before percent-decoding. |
| Percent-decode | WHATWG URL 1.3 | `%` followed by two hex digits (upper or lower case) is decoded to one byte. Any `%` not followed by two hex digits is left as-is. |
| Byte order mark | WHATWG URL 5.1 ("UTF-8 decode without BOM") | A leading `U+FEFF` in a name or value is preserved. |

Leaving stray `%` characters intact matches real client behavior. Under WHATWG URL 4.4, the URL parser's query state treats an invalid `%` escape as a non-fatal validation error (section 1.1) and appends the `%` verbatim. As a result, a typed URL such as `?q=100%` is sent with the literal `%`. By contrast, the form serializer (WHATWG URL 5.2) encodes `%` as `%25` because `%` belongs to the form percent-encode set.

## Captures

Form captures are stored in `chrome-forms.txt` (headless Chrome 158 through HAProxy 3), `curl-forms.txt` (curl 8), `node-forms.txt` (Node 26 fetch), `python-forms.txt` (Python 3.15 urllib), and `ruby-forms.txt` (Ruby `net/http`), and are asserted in `test/test_form_captures.rb`.

* A `%` not followed by two hex digits arrives verbatim: Chrome sends `/browser/fetch-get?q=100%&x=caf%C3%A9%20au%20lait&y=%zz` for `fetch("/browser/fetch-get?q=100%&x=café au lait&y=%zz")`, Node sends `pct=100%`, and curl sends `q=100%&x=café&y=%zz` with raw UTF-8 bytes for `é`. HAProxy forwards the Chrome and Node targets unchanged.
* For form submissions, Chrome, Node, Python, and Ruby all send `q=caf%C3%A9+au+lait&tags%5B%5D=a%26b&pct=100%25` in both GET queries and POST bodies. curl `--data-urlencode` leaves brackets unencoded (`tags[]`) and uses lowercase hex in GET targets (`caf%c3%a9`).
* Chrome encodes textarea line breaks as `%0D%0A`.
* In URLs passed to `fetch`, Chrome and Node encode spaces as `%20` and leave `[` and `]` unencoded.

## Narrower than WHATWG URL

| Rule id | Section narrowed | Condition | Response |
|---|---|---|---|
| `QUERY-UTF8` | WHATWG URL 5.1 | A name or value is not valid UTF-8 after percent-decoding. | 400 |
| `QUERY-LENGTH` | none (Tana limit) | The query string exceeds 16,384 bytes. | 400 |
| `QUERY-PAIRS` | none (Tana limit) | The query string has more than 512 pairs (empty segments are not counted). | 400 |
| `QUERY-FORM-LENGTH` | none (Tana limit) | The form body exceeds the `max_length` argument of `parse_form` (1,048,576 bytes by default). | 400 |
| `QUERY-FORM-PAIRS` | none (Tana limit) | The form body has more than 4096 pairs (empty segments are not counted). | 400 |

The reasons and evidence for these narrowings are as follows:

* The parser in WHATWG URL 5.1 uses "UTF-8 decode without BOM," which substitutes replacement characters for invalid byte sequences. Because both the form serializer (5.2) and the URL query state (4.4) percent-encode UTF-8 bytes for characters above `U+007E`, normal form submissions and typed text arrive as valid UTF-8. However, a manually crafted escape such as `%FF` is passed through unchanged by browsers and rejected with 400 by Tana, because version 1 of Tana supports UTF-8 only.
* All four limits are provisional. The query limits (16,384 bytes and 512 pairs) match boxcar. The default 1,048,576-byte form limit matches `Tana::Server::Config#body_buffer_limit` (the size up to which Tana buffers a request body in memory), and callers pass the configured value. The 4096-pair form limit matches Rack 3.2's default `PARAMS_LIMIT` (`lib/rack/query_parser.rb`).

## Choices

* `Tana::Query#[]` returns the value of the first pair matching the name, and `Tana::Query#values` returns all matching values in order, matching `URLSearchParams#get` and `#getAll` (WHATWG URL 6.2).
* Names are compared byte for byte after decoding, with no case folding.
* `Tana::Query` does not parse nested parameter names. For example, `tags[]=a` is stored under the literal key `tags[]`, because the bracket convention used by Rack and Rails is not part of WHATWG URL.
* `Tana::Percent.decode` tags its return value as UTF-8 without validating the bytes; UTF-8 validation is performed by `Tana::Query.parse`.
* Percent-decoded NUL (`%00`) and other control characters are valid UTF-8 and are accepted.

## Unverified

* Because WHATWG URL 1.3's query percent-encode set includes C0 controls, bytes above `U+007E`, SP, `"`, `#`, `<`, and `>`, browsers percent-encode those characters. `Tana::Query` itself accepts raw UTF-8 bytes if passed directly, though request targets arriving over HTTP/1.1 or HTTP/2 are rejected earlier by `REQUEST-PATH-FORM` (`docs/policy/request_fields.md`) if they contain bytes below `0x21`, `#`, or bytes `0x7f` and above. (For example, curl's raw UTF-8 `é` in `curl-forms.txt` is rejected by `REQUEST-PATH-FORM`.) What HAProxy and nginx do with raw control bytes or spaces in a request target has not been captured.
* It is unverified how nginx handles a `%` not followed by two hex digits in a query string (HAProxy forwards it unchanged in `chrome-forms.txt` and `node-forms.txt`).
* Firefox and Safari query forms were not captured (`ruby test/captures/tool/capture.rb firefox forms` and `safari forms` can record them interactively).
* It is unverified whether any current client sends non-UTF-8 form bodies or queries. WHATWG URL 5.1 notes that legacy servers may need non-UTF-8 encodings or `_charset_` handling; Tana supports neither.
* The four size and pair limits are not backed by production measurements.
* The web-platform-tests fixtures for `url/urlencoded-parser` have not been run against `Tana::Query`.
