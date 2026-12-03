# Request field policy

The rules of `Tana::HTTP2::RequestFields`. A `Tana::Error` from `Tana::HTTP2::RequestFields.check` or `check_trailers` carries the rule id of one entry below. `Tana::HTTP2::Connection` answers each rule with `:status 400` and the rule id as the body, when the send windows of the peer have room for the body. `Tana::HTTP2::RequestFields.malformed?` separates the two groups below. The capture files are in `test/captures/` (curl 8.7.1, HAProxy 3.5.0, nginx 1.31.10, Chrome 158 through HAProxy, recorded on 2026-12-03). The RFC text was compared on 2026-12-03.

## Rules of RFC 9113 and RFC 8441 as written

A request that breaks one of these rules is malformed. Tana answers `:status 400` with the rule id and then resets the stream with PROTOCOL_ERROR. RFC 9113 8.1.1 requires the stream error and permits the response before the reset. Behind a proxy, a reset alone reaches the client as a 502 with no reason.

| Rule id | Section | Condition |
|---|---|---|
| `REQUEST-METHOD` | RFC 9110 9.1 | The method is empty or contains a byte outside the HTTP token grammar. |
| `REQUEST-SCHEME` | RFC 3986 3.1 | The scheme must start with an ASCII letter. The remaining characters may be letters, digits, `+`, `-` or `.`. |
| `REQUEST-FIELD-NAME` | RFC 9113 8.2.1 | A field name is empty or has a byte in 0x00-0x20, 0x41-0x5a or 0x7f-0xff, or a colon after the first byte. |
| `REQUEST-FIELD-VALUE` | RFC 9113 8.2.1, RFC 9110 5.5 | A field value has a control octet (`0x00`-`0x1f` other than HTAB `0x09`, or DEL `0x7f`). |
| `REQUEST-FIELD-WHITESPACE` | RFC 9113 8.2.1 | A field value starts or ends with SP or HTAB. |
| `REQUEST-CONNECTION-FIELD` | RFC 9113 8.2.2 | The request has `connection`, `keep-alive`, `proxy-connection`, `transfer-encoding` or `upgrade`. |
| `REQUEST-TE` | RFC 9113 8.2.2 | `te` has a value other than `trailers`. |
| `REQUEST-PSEUDO-UNKNOWN` | RFC 9113 8.3 | A pseudo-header field is not a request field. |
| `REQUEST-PSEUDO-ORDER` | RFC 9113 8.3 | A pseudo-header field follows a regular field. |
| `FIELDS-PSEUDO-REPEATED` | RFC 9113 8.3 | A pseudo-header field occurs twice. |
| `REQUEST-PSEUDO-MISSING` | RFC 9113 8.3.1 | `:method` is absent, or `:scheme` or `:path` is absent on a request other than CONNECT. |
| `REQUEST-PATH-EMPTY` | RFC 9113 8.3.1 | `:path` is empty. |
| `REQUEST-AUTHORITY-USERINFO` | RFC 9113 8.3.1 | `:authority` has `@`. The RFC states the rule for the sender. |
| `REQUEST-CONNECT` | RFC 9113 8.5, RFC 8441 section 4 | A CONNECT request has `:scheme` or `:path` without `:protocol`, or has no `:authority`; an extended CONNECT request lacks `:scheme`, `:path`, `:authority` or a `:protocol` value; a request other than CONNECT has `:protocol`. |
| `REQUEST-TRAILER-PSEUDO` | RFC 9113 8.1 | A trailer section has a pseudo-header field. |
| `REQUEST-CONTENT-LENGTH-MISMATCH` | RFC 9113 8.1.1 | The DATA bytes differ from `content-length`. Raised by `Tana::HTTP2::Connection`. A mismatch found after the request head reached the app is a stream error with no response. |

Captures: the requests in the capture files pass these rules, except the value with leading and trailing spaces that nginx forwards from an HTTP/2 client and that curl sends with trailing spaces (`nginx-repeat.txt`, `curl-repeat.txt`). HAProxy sends `:scheme https` on a cleartext hop, and `:scheme` has no rule here (RFC 9113 8.3.1 does not restrict the scheme).

## Unverified: narrower rules with a 400 response

Implemented, and not yet part of the policy, because the client standard has not been read. Tana answers `:status 400` with the rule id, and resets a stream whose request is unfinished with NO_ERROR.

| Rule id | Condition | Evidence so far |
|---|---|---|
| `FIELDS-SINGLETON-REPEATED` | `content-length`, `content-type` or `host` occurs twice. | See `policy/fields.md`. |
| `REQUEST-HOST-MISMATCH` | `host` differs from `:authority`. | RFC 9113 8.3.1 says a server should treat the request as malformed. nginx answers 400; HAProxy drops the `host` field (`nginx-repeat.txt`, `haproxy-repeat.txt`). |
| `REQUEST-FIELD-UNDERSCORE` | A field name has `_`. | curl and HAProxy forward the field; nginx drops the field (`curl-repeat.txt`, `haproxy-repeat.txt`, `nginx-repeat.txt`). No browser capture. |
| `REQUEST-CONTENT-LENGTH` | `content-length` is not one decimal number of 1 to 18 digits. | RFC 9110 8.6. The 18-digit bound is a Tana limit. |
| `REQUEST-PATH-FORM` | `:path` does not start with `/` (and is not `*` on OPTIONS), or contains a space or control octet (`<= 0x20` or `0x7f`). | The capture files have origin-form paths; raw spaces and control octets are smuggling/injection vectors. |
| `REQUEST-CONNECT-PLAIN` | CONNECT without `:protocol`. | Tana has no TCP tunnel. The status (400, 405 or 501) is open. |

## Host and authority

Added on 2026-12-03 after the rack-proof run (`test/integration/test_rack_proof.rb`). Both rules are narrower rules of Tana with a 400, and a stream whose request is unfinished is reset with NO_ERROR.

| Rule id | Section | Condition |
|---|---|---|
| `REQUEST-HOST-MISSING` | RFC 9113 8.3.1, RFC 9112 3.2 | The request has no `:authority` and no `host` field. A request with `:authority` alone or with `host` alone passes. A request whose `:path` is the health path of the server (`Config#health_path`) passes with neither. |
| `REQUEST-AUTHORITY-SYNTAX` | RFC 9110 7.2, RFC 3986 3.2.2 and 3.2.3 | `:authority`, or `host` on a request with no `:authority`, is not a host and an optional port. The host is a registered name of letters, digits, `-`, `.` and `_`, an IPv4 address, or an IPv6 address in brackets; the port is 1 to 5 digits up to 65535. |

- A registered name: RFC 3986 3.2.2 permits `reg-name` with sub-delims and percent-encoding, and permits an empty host. Tana accepts the bytes a browser sends after the host parser of WHATWG URL, which lowercases, maps a non-ASCII host to punycode and refuses forbidden host code points. A percent-encoded host (`caf%C3%A9.example`) and a non-ASCII host get a 400. `_` is accepted because hosts in use have it. An IPv4 address passes as a registered name; its octets are not checked.
- Refused: an empty host, `[]`, an IPv6 address with a zone id, `IPvFuture`, an empty port (`example.com:`), a port above 65535, and a byte after the closing bracket other than `:`.
- WHATWG URL was not read again for this rule; the host parser is cited from the reading of 2026-12-03 for `Tana::Query` and from memory.
- Evidence: rack-proof sends `Host:[]` and a request with no Host field through HAProxy and nginx, and both reached the app before the rules (`HTTP-HOST-INVALID`, `HTTP-HOST-MISSING`).
- The health path is exempt because the HTTP check of HAProxy, `http-check send meth GET uri /up`, sends no Host header, so the check arrives with no `:authority` and no `host` (`test_haproxy_check_with_no_host_header`). The server answers the health path itself, so no app sees the request. `hdr host localhost` on the check line is recommended and not required. `tana health` sends `:authority`.

## Open

