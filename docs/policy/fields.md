# Fields policy

This document covers the rules of `Tana::Fields` and `Tana::Response`, compared against RFC 9110, RFC 9112, RFC 9113, and WHATWG Fetch. When `Tana::Fields#check` raises a `Tana::Error`, it carries one of the rule ids below. Capture files in `test/captures/` (recorded using curl 8, HAProxy 3, nginx 1.31, and Chrome 158 through HAProxy) are replayed by `test/test_captures.rb`.

Every field name belongs to one of four policies: `PSEUDO`, `SINGLETON`, `JOINED`, or `LIST` (plus `SEPARATE` for `set-cookie`). Any name not listed in `Tana::HTTP2::FieldName` defaults to `LIST`.

## Rules of RFC 9113 as written

### `FIELDS-PSEUDO-REPEATED`: repeated pseudo-header field

Under RFC 9113 8.3, each pseudo-header field name may appear at most once in a field block, and a request violating this rule is malformed (RFC 9113 8.1.1). Tana responds with a stream error (`PROTOCOL_ERROR`).

### `cookie` fields are joined with `; `

RFC 9113 8.2.3 allows clients to split `cookie` across multiple header fields and requires servers to join them with `; ` before passing them to non-HTTP/2 contexts. In the captures, curl sends three `cookie` fields for three `-H cookie:` flags (`curl-cookies.txt`). HAProxy and nginx forward three `cookie` fields for an HTTP/1.1 client sending three header lines, and one combined `a=1; b=2; c=3` field for an HTTP/2 client (`haproxy-cookies.txt`, `nginx-cookies.txt`). Tana accepts repeated `cookie` fields, and `Tana::Fields#[]` returns the joined value.

### `FIELDS-NAME` and `FIELDS-VALUE`: fields added by an application

Under RFC 9113 8.2.1, `Tana::Fields#add` and `#set` require field names to be valid RFC 9110 5.6.2 tokens (rejecting pseudo-header names), and require field values to contain no NUL, CR, or LF and no leading or trailing SP or HTAB. Violations raise `Tana::Error` in the application.

Because RFC 9113 8.2.1 requires field names to be lowercase before HTTP/2 encoding, `#add` and `#set` convert ASCII `A`–`Z` to `a`–`z` (so `response["Content-Type"] = "text/plain"` emits `content-type`). The Rack adapter performs the same conversion. Likewise, because RFC 9110 5.1 makes field names case-insensitive, `#[]`, `#values`, `#include?`, and `#delete` lowercase ASCII letters during lookup (so `request["User-Agent"]` returns the `user-agent` value). Bytes outside ASCII `A`–`Z` are left untouched, so `\u212Aeep-alive` (Kelvin sign) raises `FIELDS-NAME`.

### `set-cookie` is not joined

Per RFC 9110 5.3, `set-cookie` uses the `SEPARATE` policy: `Tana::Fields#[]` returns the first value, and `#values` returns all values individually without comma-joining.

## Rules of `Tana::Response`

`Tana::Response` raises `Tana::Error` inside the application when the response API is misused. The server turns an unhandled error before the response head is sent into a 500 response, and resets the stream with `INTERNAL_ERROR` after the response head has been sent.

| Rule id | Condition |
|---|---|
| `RESPONSE-CONNECTION-FIELD` | The response or its trailers include `connection`, `keep-alive`, `proxy-connection`, `transfer-encoding`, or `upgrade` (RFC 9113 8.2.2). |
| `RESPONSE-CONTENT-LENGTH` | The number of body bytes written does not match the `content-length` set by the application (RFC 9113 8.1.1). |
| `RESPONSE-STATUS` | A final status is outside 200–599, or an informational status is outside 100–199 or is 101 (RFC 9113 8.6). |
| `RESPONSE-HEAD-SENT` | The status or a header field is modified after the response head has already been sent. |
| `RESPONSE-FINISHED` | The application writes after the response has already finished. |
| `FIELDS-SINGLETON-REPEATED` | The response sets `content-length`, `content-type`, or `host` more than once. |

Responses to `HEAD` requests and responses with status 204, 205, or 304 carry no body (RFC 9110 9.3.2, 6.4.1, and 15.3.6): `write` discards bytes and `deliver` sends only the head. A 204 response omits any `content-length` set by the application (RFC 9110 8.6), a 205 response sends `content-length: 0` (RFC 9110 15.3.6), and a 304 response preserves the application's `content-length`.

Tana answers unsupported HTTP/2 expectations with 417 (`REQUEST-EXPECT`).

When a request carries `expect: 100-continue` (compared case-insensitively) and has a body to follow, Tana sends a `100` informational head as soon as the request head arrives, before invoking the application (RFC 9110 10.1.1). If the request's `content-length` exceeds `Config#max_body_size`, the server answers with 413 (`LIMIT-BODY`) and omits `100`. Requests that already end on the `HEADERS` frame do not receive `100`.

## Field combination and singleton rules

See `docs/policy/request_fields.md` for the full request-field coverage matrix.

### `FIELDS-SINGLETON-REPEATED`: duplicate `content-length`, `content-type`, or `host`

* Under RFC 9112 3.2, duplicate `Host` headers on HTTP/1.1 require a 400 response. Under RFC 9110 8.6 and RFC 9112 6.3, differing `Content-Length` values must be rejected and repeated identical decimal values may also be rejected (the collapse option is optional), so Tana's rejection is permitted. For `content-type`, RFC 9110 8.3 defines it as a singleton without mandating rejection, so rejecting duplicate `content-type` lines is deliberately stricter than the RFC.
* Under WHATWG Fetch 2.2.2, `Host` and `Content-Length` are forbidden request-header names, preventing scripts from duplicating them and ensuring browsers emit at most one of each. Although `Content-Type` is not forbidden, `Headers#append` combines duplicate values into a single comma-separated header. As a result, spec-compliant browsers never send duplicate `host`, `content-length`, or `content-type` fields.
* In the captures, curl sends duplicate fields when given repeated `-H` flags (`curl-repeat.txt`). HAProxy collapses identical `content-length` values, rejects differing ones, and forwards a single `host` (`haproxy-repeat.txt`). nginx returns 400 for duplicate `content-length` or `host` fields (`nginx-repeat.txt`). Because both proxies forward duplicate `content-type` fields unchanged, rejecting them in Tana prevents content-type confusion behind either proxy.
* Violations return 400 during request validation, or raise `Tana::Error` during response validation.

### Repeated `LIST` fields are joined with `, `

RFC 9110 5.3 combines repeated list-based fields in order separated by a comma (recommending `, `), and WHATWG Fetch 2.2.2 (`header list/get`) likewise joins repeated values with `, `. Both HAProxy and nginx forward duplicate `accept` and `x-forwarded-for` fields as separate fields (`haproxy-repeat.txt`, `nginx-repeat.txt`).

### Repeated unknown pseudo-header fields

An unrecognized pseudo-header such as `:foo` has id 0 in `Tana::HTTP2::FieldName`, so `Tana::Fields#check` alone classifies it as `LIST`. However, `Tana::HTTP2::RequestFields.check` rejects any undefined pseudo-header on its first appearance with `REQUEST-PSEUDO-UNKNOWN` (RFC 9113 8.3), so repeated unknown pseudo-headers never pass request validation.

## Capture notes

Additional behaviors observed in `test/captures/` and covered in `docs/policy/request_fields.md`:

* HAProxy sends `host` without `:authority` for HTTP/1.1 clients, and sends `:scheme https` on a cleartext hop (`haproxy-plain.txt`). nginx sends `:authority` after `:path` (`nginx-plain.txt`).
* HAProxy forwards header names containing `_` (such as `x_under`), whereas nginx drops them (`haproxy-repeat.txt`, `nginx-repeat.txt`).
* nginx forwards header values with leading and trailing spaces from HTTP/2 clients unchanged, whereas HAProxy strips those spaces (`nginx-repeat.txt`, `haproxy-repeat.txt`).
* When `host` differs from `:authority`, HAProxy drops `host` and returns 200, whereas nginx returns 400 (`haproxy-repeat.txt`, `nginx-repeat.txt`).
