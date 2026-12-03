# Fields policy

The rules of `Tana::Fields`. A `Tana::Error` from `Tana::Fields#check` carries the rule id of one entry below. The capture files are in `test/captures/` and are replayed by `test/test_captures.rb`. The capture versions are curl 8.7.1, HAProxy 3.5.0, nginx 1.31.10 and Chrome 158 (through HAProxy), recorded on 2026-12-03.

Each field name has one policy: PSEUDO, SINGLETON, JOINED or LIST. A name outside the table of `Tana::HTTP2::FieldName` is a LIST.

## Rules of RFC 9113 as written

### `FIELDS-PSEUDO-REPEATED`: a pseudo-header field occurs twice

- RFC section: RFC 9113 8.3. A pseudo-header field name occurs at most once in a field block, and a request that breaks the rule is malformed (RFC 9113 8.1.1).
- Response: stream error, PROTOCOL_ERROR.

### `cookie` fields are joined with `; `

- RFC section: RFC 9113 8.2.3 lets a client split `cookie` into several fields with one or more cookie pairs each, and requires the fields to be joined with `; ` before they reach a context other than HTTP/2.
- Captures: curl sends three `cookie` fields for three `-H cookie:` options (`curl-cookies.txt`). HAProxy and nginx forward three `cookie` fields for an HTTP/1.1 client that sent three lines, and one field `a=1; b=2; c=3` for an HTTP/2 client that sent three fields (`haproxy-cookies.txt`, `nginx-cookies.txt`).
- Response: accepted. `Tana::Fields#[]` returns the joined value.

### `FIELDS-NAME` and `FIELDS-VALUE`: fields an app adds

- RFC section: RFC 9113 8.2.1. `Tana::Fields#add` and `#set` take a name that is a token of RFC 9110 5.6.2, and a value with no NUL, CR or LF and no SP or HTAB at its start or end. A pseudo-header field name is refused.
- Case: RFC 9113 8.2.1 requires a field name to be converted to lowercase before HTTP/2 encodes it. `#add` and `#set` convert A to Z in the name to a to z, so `response["Content-Type"] = "text/plain"` sends `content-type`. The Rack adapter converts Rack header names the same way. RFC 9110 5.1 makes field names case-insensitive, so `#[]`, `#values`, `#include?` and `#delete` convert the name too: `request["User-Agent"]` returns the `user-agent` value. Bytes outside A to Z are left as written, so `\u212Aeep-alive` (KELVIN SIGN) raises `FIELDS-NAME`.
- Response: `Tana::Error` raised in the app.

### `set-cookie` is not joined

- RFC section: RFC 9110 5.3. `set-cookie` has the SEPARATE policy: `Tana::Fields#[]` returns the first value and `#values` returns each value.

## Rules of `Tana::Response`

`Tana::Response` raises `Tana::Error` in the app for a misuse of the response. The server at build step 4 turns an error after the response head into RST_STREAM and an error before the response head into a 500.

| Rule id | Condition |
|---|---|
| `RESPONSE-CONNECTION-FIELD` | The response or its trailers have `connection`, `keep-alive`, `proxy-connection`, `transfer-encoding` or `upgrade` (RFC 9113 8.2.2). |
| `RESPONSE-CONTENT-LENGTH` | The body bytes written differ from the `content-length` the app set (RFC 9113 8.1.1). |
| `RESPONSE-STATUS` | A final status outside 200 to 599, or an informational status outside 100 to 199, or 101 (RFC 9113 8.6). |
| `RESPONSE-HEAD-SENT` | The status or a field is set after the response head was sent. |
| `RESPONSE-FINISHED` | A write after the response was finished. |
| `FIELDS-SINGLETON-REPEATED` | The response has `content-length`, `content-type` or `host` twice. |

A response to HEAD and a response with status 204, 205 or 304 has no body (RFC 9110 9.3.2, 6.4.1 and 15.3.6): `write` drops the bytes and `deliver` sends the head alone. A 204 response is sent without the `content-length` the app set (RFC 9110 8.6), a 205 response has `content-length: 0` (RFC 9110 15.3.6), and a 304 response keeps the `content-length` the app set.

A request with `expect: 100-continue` (the token compared without case) and a body to come gets a `100` head when the request head arrives, before the app is called (RFC 9110 10.1.1). A request with a `content-length` above `Config#max_body_size` gets the 413 of `LIMIT-BODY` in place of the `100`, and a request that ended with its HEADERS frame gets no `100`.

## Unverified

Implemented in `Tana::Fields`, and not yet part of the policy, because the client standard has not been read. The RFC text was compared on 2026-12-03.

### `FIELDS-SINGLETON-REPEATED`: `content-length`, `content-type` or `host` occurs twice

- RFC sections: for `host`, RFC 9112 3.2 requires a 400 for an HTTP/1.1 request with more than one Host field line. For `content-length`, RFC 9110 8.6 permits a recipient to reject a value that repeats one decimal number, or to replace the value with one instance, so the rule is narrower than the RFC. For `content-type`, RFC 9110 8.3 defines a singleton field and requires no rejection, so the rule is narrower than the RFC.
- Client standard to read: WHATWG Fetch, for the fields a browser sends once.
- Captures: curl sends a field twice when the command line has the field twice (`curl-repeat.txt`). HAProxy forwards one `content-length` for two equal values, refuses two different values, and forwards one `host` (`haproxy-repeat.txt`). nginx answers 400 to two `content-length` fields and to two `host` fields (`nginx-repeat.txt`). Both proxies forward two `content-type` fields as two fields, so behind either proxy this rule is the one that refuses a repeated `content-type`.
- Intended response: 400.

### Repeated LIST fields are joined with `, `

- RFC section: RFC 9110 5.3 combines the field line values in order, separated by a comma and optional whitespace, and recommends comma and space.
- Captures: both proxies forward two `accept` fields and two `x-forwarded-for` fields as two fields each (`haproxy-repeat.txt`, `nginx-repeat.txt`).

### A repeated pseudo-header field with an unknown name

- A name such as `:foo` has id 0 and is read as a LIST. RFC 9113 8.3 makes an undefined pseudo-header field malformed, and the rule belongs to the request validation of build step 2.

### Fields seen in the captures that later rules cover

- HAProxy sends `host` and no `:authority` for an HTTP/1.1 client, and `:scheme https` on a cleartext hop (`haproxy-plain.txt`). nginx sends `:authority` after `:path` (`nginx-plain.txt`).
- HAProxy forwards a field name with `_` (`x_under`). nginx drops the field (`haproxy-repeat.txt`, `nginx-repeat.txt`).
- nginx forwards a value with leading and trailing spaces from an HTTP/2 client unchanged. HAProxy strips the spaces (`nginx-repeat.txt`, `haproxy-repeat.txt`).
- HAProxy drops a `host` field that differs from `:authority` and answers 200. nginx answers 400 (`haproxy-repeat.txt`, `nginx-repeat.txt`).
