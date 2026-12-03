# Request field policy

This document covers the rules of `Tana::HTTP2::RequestFields`, compared against RFC 9110, RFC 9112, RFC 9113, RFC 3986, RFC 8441, WHATWG Fetch, and WHATWG URL. When `Tana::HTTP2::RequestFields.check` or `check_trailers` raises a `Tana::Error`, it carries one of the rule ids below. `Tana::HTTP2::Connection` responds with `:status 400` (or 501 for unsupported plain `CONNECT`) and the rule id as the body whenever the peer's send window has room. `Tana::HTTP2::RequestFields.malformed?` distinguishes malformed requests from Tana's narrower rules. Capture files in `test/captures/` were recorded using curl 8, HAProxy 3, nginx 1.31, and Chrome 158 (through HAProxy).

## Rules of RFC 9113 and RFC 8441 as written

A request that violates one of these rules is malformed. Tana answers with `:status 400` and the rule id, then resets the stream with `PROTOCOL_ERROR`. RFC 9113 8.1.1 requires the stream error and permits sending a response beforehand; behind a reverse proxy, a reset alone surfaces to clients as an unexplained 502.

| Rule id | Section | Condition |
|---|---|---|
| `REQUEST-METHOD` | RFC 9110 9.1 | `:method` is empty or contains a byte outside the HTTP token grammar. |
| `REQUEST-SCHEME` | Tana | `:scheme` is neither `http` nor `https`. |
| `REQUEST-FIELD-NAME` | RFC 9113 8.2.1 | A field name is empty, contains a byte in `0x00-0x20`, `0x41-0x5a`, or `0x7f-0xff`, or contains `:` after the first byte. |
| `REQUEST-FIELD-VALUE` | RFC 9113 8.2.1, RFC 9110 5.5 | A field value contains a control octet (`0x00-0x1f` other than HTAB `0x09`, or DEL `0x7f`). |
| `REQUEST-FIELD-WHITESPACE` | RFC 9113 8.2.1 | A field value starts or ends with SP or HTAB. |
| `REQUEST-CONNECTION-FIELD` | RFC 9113 8.2.2 | The request contains `connection`, `keep-alive`, `proxy-connection`, `transfer-encoding`, or `upgrade`. |
| `REQUEST-TE` | RFC 9113 8.2.2 | `te` has a value other than `trailers`. |
| `REQUEST-PSEUDO-UNKNOWN` | RFC 9113 8.3 | A pseudo-header is not a valid request pseudo-header. |
| `REQUEST-PSEUDO-ORDER` | RFC 9113 8.3 | A pseudo-header appears after a regular header field. |
| `FIELDS-PSEUDO-REPEATED` | RFC 9113 8.3 | A pseudo-header occurs more than once. |
| `REQUEST-PSEUDO-MISSING` | RFC 9113 8.3.1 | `:method` is missing, or `:scheme` or `:path` is missing on a non-`CONNECT` request. |
| `REQUEST-PATH-EMPTY` | RFC 9113 8.3.1 | `:path` is empty. |
| `REQUEST-AUTHORITY-USERINFO` | RFC 9113 8.3.1 | `:authority` contains `@` (defined as a sender prohibition in the RFC). |
| `REQUEST-HOST-MISMATCH` | [RFC 9113 §8.3.1](https://www.rfc-editor.org/rfc/rfc9113.html#section-8.3.1) | `:authority` and `host` still differ after ASCII case folding and stripping the scheme's default port (both fields must be syntactically valid). |
| `REQUEST-CONNECT` | RFC 9113 8.5, RFC 8441 section 4 | Plain `CONNECT` includes `:scheme` or `:path` without `:protocol`, or omits `:authority`; extended `CONNECT` omits `:scheme`, `:path`, `:authority`, or a `:protocol` value; or a non-`CONNECT` request includes `:protocol`. |
| `REQUEST-TRAILER-PSEUDO` | RFC 9113 8.1 | A trailer section contains a pseudo-header field. |
| `REQUEST-TRAILER-FIELD` | Tana | Request trailers contain framing, routing, authentication, connection, or content-processing fields (also applied to chunked HTTP/1.1 trailers). |
| `REQUEST-CONTENT-LENGTH-MISMATCH` | RFC 9113 8.1.1 | Received `DATA` bytes do not match `content-length` (enforced by `Tana::HTTP2::Connection`; if discovered after the request head was dispatched to the app, the stream resets with no response). |

All captured requests pass these rules except header values with leading or trailing spaces forwarded by nginx from HTTP/2 clients or sent directly by curl (`nginx-repeat.txt`, `curl-repeat.txt`). HAProxy sends `:scheme https` over cleartext hops, while the listener and proxy configuration decide the scheme passed to Rack.

## Narrower rules with a 400 response

For these narrower rules, Tana responds with `:status 400` and the rule id, and resets unfinished request streams with `NO_ERROR` (`RequestFields.malformed?` returns `false`).

| Rule id | Condition | RFC and WHATWG comparison |
|---|---|---|
| `FIELDS-SINGLETON-REPEATED` | `content-length`, `content-type`, or `host` appears more than once. | RFC 9112 3.2 requires 400 for duplicate `Host`; RFC 9110 8.6 permits 400 for duplicate `Content-Length`; RFC 9110 8.3 defines `Content-Type` as a singleton without requiring 400. WHATWG Fetch 2.2.2 forbids scripts from setting `Host` or `Content-Length` and combines `Headers#append` values into one wire field, so browsers never emit duplicate lines. Rejecting duplicate `content-type` is deliberately stricter to prevent proxy/app MIME confusion (`docs/policy/fields.md`). |
| `REQUEST-FIELD-UNDERSCORE` | A field name contains `_` (`0x5f`). | Deliberately stricter than both the RFCs and Fetch. RFC 9110 5.6.2 (`tchar`), RFC 9113 8.2.1, and WHATWG Fetch 2.2.2 all permit `_`, so direct `fetch()` calls can send underscore headers. Tana rejects `_` to prevent CGI/Rack `HTTP_X_FOO` collisions between `X-Foo` and `X_Foo`, matching nginx's default `underscores_in_headers off` (curl and HAProxy forward `_` in `*-repeat.txt`). |
| `REQUEST-CONTENT-LENGTH` | `content-length` is not a single decimal number of 1 to 18 digits. | RFC 9110 8.6 (`1*DIGIT`) has no digit cap and allows rejecting comma-separated duplicates. WHATWG Fetch forbids script-set `Content-Length`, and browsers emit a single non-negative decimal integer. Capping at 18 digits (~1 EB) keeps values within signed 64-bit integer range. |
| `REQUEST-PATH-FORM` | `:path` does not start with `/` (or equal `*` for `OPTIONS`), or contains raw bytes below `0x21`, `#`, or bytes `0x7f` and above. | Non-ASCII octets must be percent-encoded on both HTTP/1.1 and HTTP/2. As a result, the raw UTF-8 query in curl's typed form capture receives 400. |

## Unsupported method

`REQUEST-CONNECT-PLAIN` returns 501 for a valid plain `CONNECT` request because Tana does not implement proxy tunnels ([RFC 9110 §15.6.2](https://www.rfc-editor.org/rfc/rfc9110.html#section-15.6.2)). If the request stream is unfinished, Tana follows up with a `NO_ERROR` reset. A malformed `CONNECT` still receives 400 and `PROTOCOL_ERROR`, while extended `CONNECT` continues to follow RFC 8441.

## Host and authority

These rules were added based on `rack-proof` testing (`test/integration/test_rack_proof.rb`) and verified against the WHATWG URL host parser. Both are narrower Tana rules returning 400 (with `NO_ERROR` if the stream is unfinished).

| Rule id | Section | Condition |
|---|---|---|
| `REQUEST-HOST-MISSING` | RFC 9113 8.3.1, RFC 9112 3.2 | Both `:authority` and `host` are absent. Having either field alone passes, and exact requests to `Config#health_path` are exempt. |
| `REQUEST-AUTHORITY-SYNTAX` | RFC 9110 7.2, RFC 3986 3.2.2 and 3.2.3, WHATWG URL 3.5 | `:authority` or `host` is not a valid host with an optional port. Valid hosts are registered names using letters, digits, `-`, `.`, and `_`, IPv4 addresses, or bracketed IPv6 addresses; ports must be 1 to 5 digits up to 65535. |

* RFC 3986 3.2.2 allows `reg-name` to include sub-delims, percent-encoding, and empty hosts. However, for special schemes (`http`, `https`, `ws`, `wss`), the WHATWG URL host parser rejects forbidden host and domain code points (such as C0 controls, spaces, `#`, `/`, `%`, `@`, and `U+007F`), normalizes IPv4 to dotted-quad, parses bracketed IPv6, and applies IDNA `ToASCII` (lowercase Punycode) to non-ASCII domains. Therefore, browsers never send percent-encoded hosts (`caf%C3%A9.example`), raw non-ASCII hosts, empty hosts, `IPvFuture`, or IPv6 zone ids on `http` or `https`. Tana accepts `_` in host labels because internal hostnames use it, and accepts IPv4 strings as registered names without per-octet range validation.
* Tana rejects empty hosts, `[]`, IPv6 addresses with zone ids, `IPvFuture`, empty ports (`example.com:`), ports above 65535, and any byte other than `:` after a closing `]`.
* Before these rules were added, `rack-proof` sent `Host:[]` and a request with no `Host` header through HAProxy and nginx, and both reached the application (`HTTP-HOST-INVALID`, `HTTP-HOST-MISSING`).
* The health path is exempt because HAProxy's HTTP health check (`http-check send meth GET uri /up`) omits the `Host` header, arriving with neither `:authority` nor `host` (`test_haproxy_check_with_no_host_header`). Because Tana handles the health path itself without invoking the application, no application sees the request. Adding `hdr host localhost` to HAProxy's check line is still recommended, and `tana health` always sends `:authority`.

## Coverage matrix

The matrix below links each `Tana::Fields` and `Tana::HTTP2::RequestFields` rule to its specification source, Tana's behavior, automated tests, and any remaining gaps. HTTP/1.1 requests (`Tana::HTTP1::Request#parse`) and chunked trailers pass through `RequestFields.check` and `check_trailers` as well.

| Rule id | Spec source | Tana behavior | Executable tests | Evidence gaps / open decisions |
|---|---|---|---|---|
| `FIELDS-NAME` | RFC 9110 5.6.2, RFC 9113 8.2.1 | Raises `Tana::Error` on invalid app-added field names (including pseudo-headers and non-ASCII). | `test/test_fields.rb`: `test_add_and_set_check_the_name_and_the_value`, `test_add_and_set_store_the_name_in_lowercase` | None. |
| `FIELDS-VALUE` | RFC 9110 5.5, RFC 9113 8.2.1 | Raises `Tana::Error` on C0 (except HTAB), DEL, or leading/trailing OWS in app-added values. | `test/test_fields.rb`: `test_add_and_set_check_the_name_and_the_value` | None. |
| `FIELDS-PSEUDO-REPEATED` | RFC 9113 8.3 | Malformed: `400` + `RST_STREAM(PROTOCOL_ERROR)`. | `test/test_fields.rb`: `test_check_refuses_a_repeated_pseudo_header_field`; `test/http2/test_request_fields.rb`: `test_pseudo_header_fields`; `test/integration/test_h2spec.rb` | None. |
| `FIELDS-SINGLETON-REPEATED` | RFC 9112 3.2, RFC 9110 8.3 & 8.6, WHATWG Fetch 2.2.2 | Narrower: `400` (+ `NO_ERROR` if unfinished) on repeated `host`, `content-length`, or `content-type`. | `test/test_fields.rb`: `test_check_refuses_a_repeated_singleton_field`, `test_check_large_block`; `test/http2/test_request_fields.rb`: `test_content_length`, `test_authority_and_host`, `test_captures` | Deliberately stricter than RFC 9110 8.3 for `content-type`. |
| `REQUEST-METHOD` | RFC 9110 9.1 & 5.6.2 | Malformed: `400` + `PROTOCOL_ERROR` on empty or non-token `:method`. | `test/http2/test_request_fields.rb`: `test_method_and_scheme_syntax` | None. |
| `REQUEST-SCHEME` | RFC 9113 8.3.1 (narrowed by Tana) | Malformed: `400` + `PROTOCOL_ERROR` outside `http` / `https`. | `test/http2/test_request_fields.rb`: `test_method_and_scheme_syntax` | Deliberately excludes non-HTTP schemes. |
| `REQUEST-FIELD-NAME` | RFC 9113 8.2.1, RFC 9110 5.6.2 | Malformed: `400` + `PROTOCOL_ERROR` on empty, uppercase, or non-`tchar` bytes (excluding `_`). | `test/http2/test_request_fields.rb`: `test_field_names`; `test/server/test_security_hardening.rb`: `test_request_fields_rejects_delimiters_and_c1_controls_and_access_log_escapes`; `test/integration/test_h2spec.rb` | None. |
| `REQUEST-FIELD-UNDERSCORE` | Narrower than RFC 9110 5.6.2, RFC 9113 8.2.1, WHATWG Fetch 2.2.2 | Narrower: `400` (+ `NO_ERROR` if unfinished) when a field name contains `_`. | `test/http2/test_request_fields.rb`: `test_field_names`, `test_malformed_rules_and_narrower_rules`, `test_captures` | Direct browser `fetch()` permits `_` in custom headers; no browser test exercises rejection directly. |
| `REQUEST-FIELD-VALUE` | RFC 9113 8.2.1, RFC 9110 5.5 | Malformed: `400` + `PROTOCOL_ERROR` on C0 (except HTAB) or DEL. | `test/http2/test_request_fields.rb`: `test_field_values`; `test/server/test_server_hardening.rb`: `test_request_control_octets_rejected_and_htab_allowed` | `obs-text` (`0x80-0xff`) is accepted per RFC 9110 5.5. |
| `REQUEST-FIELD-WHITESPACE` | RFC 9113 8.2.1 | Malformed: `400` + `PROTOCOL_ERROR` on leading or trailing SP or HTAB. | `test/http2/test_request_fields.rb`: `test_field_values`, `test_captures` | None. |
| `REQUEST-CONNECTION-FIELD` | RFC 9113 8.2.2 | Malformed: `400` + `PROTOCOL_ERROR` on `connection`, `keep-alive`, `proxy-connection`, `transfer-encoding`, or `upgrade`. | `test/http2/test_request_fields.rb`: `test_connection_specific_fields`; `test/integration/test_h2spec.rb` | None. |
| `REQUEST-TE` | RFC 9113 8.2.2 | Malformed: `400` + `PROTOCOL_ERROR` when `te` != `trailers`. | `test/http2/test_request_fields.rb`: `test_connection_specific_fields`; `test/integration/test_h2spec.rb` | None. |
| `REQUEST-PSEUDO-UNKNOWN` | RFC 9113 8.3 | Malformed: `400` + `PROTOCOL_ERROR` on unknown or response-only (`:status`) pseudo-headers. | `test/http2/test_request_fields.rb`: `test_pseudo_header_fields`; `test/integration/test_h2spec.rb` | None. |
| `REQUEST-PSEUDO-ORDER` | RFC 9113 8.3 | Malformed: `400` + `PROTOCOL_ERROR` on a pseudo-header after a regular field. | `test/http2/test_request_fields.rb`: `test_pseudo_header_fields`; `test/integration/test_h2spec.rb` | None. |
| `REQUEST-PSEUDO-MISSING` | RFC 9113 8.3.1 | Malformed: `400` + `PROTOCOL_ERROR` when `:method`, `:scheme`, or `:path` is absent (non-`CONNECT`). | `test/http2/test_request_fields.rb`: `test_pseudo_header_fields`; `test/integration/test_h2spec.rb` | None. |
| `REQUEST-PATH-EMPTY` | RFC 9113 8.3.1 | Malformed: `400` + `PROTOCOL_ERROR` on empty `:path`. | `test/http2/test_request_fields.rb`: `test_path`; `test/integration/test_h2spec.rb` | None. |
| `REQUEST-PATH-FORM` | RFC 9113 8.3.1, RFC 3986 3.3–3.5 | `400` for invalid origin-form or raw non-ASCII octets. | `test_path_requires_percent_encoded_non_ascii`, `test_captures`, `test_origin_policy_on_the_wire` | HTTP/1.1 and HTTP/2 enforce the same raw-byte rules. |
| `REQUEST-HOST-MISSING` | RFC 9113 8.3.1, RFC 9112 3.2 | Narrower: `400` when both `:authority` and `host` are absent (exempts exact `health_path`). | `test/http2/test_request_fields.rb`: `test_pseudo_header_fields`, `test_health_path_passes_with_no_host`; `test/integration/test_rack_proof.rb`; `test/integration/test_server_proxies.rb` | None. |
| `REQUEST-HOST-MISMATCH` | RFC 9113 8.3.1, [RFC 9110 §4.2.3](https://www.rfc-editor.org/rfc/rfc9110.html#section-4.2.3) | `400` + `PROTOCOL_ERROR` after normalization. | `test_origin_equivalence`, `test_origin_policy_on_the_wire` | IPv6 spellings retain their original compression and zero padding. |
| `REQUEST-AUTHORITY-USERINFO` | RFC 9113 8.3.1 | Malformed: `400` + `PROTOCOL_ERROR` if `:authority` or `host` contains `@`. | `test/http2/test_request_fields.rb`: `test_authority_syntax`, `test_authority_and_host` | None. |
| `REQUEST-AUTHORITY-SYNTAX` | RFC 9110 7.2, RFC 3986 3.2.2–3.2.3, WHATWG URL 3.5 | Narrower: `400` unless host is `[A-Za-z0-9._-]+` or bracketed IPv6 with optional port `0..65535`. | `test/http2/test_request_fields.rb`: `test_authority_syntax`; `test/integration/test_rack_proof.rb` | IPv4 octets are not range-checked (treated as registered name). |
| `REQUEST-CONTENT-LENGTH` | RFC 9110 8.6, WHATWG Fetch 2.2.2 | Narrower: `400` unless 1 to 18 ASCII digits. | `test/http2/test_request_fields.rb`: `test_content_length` | None. |
| `REQUEST-CONTENT-LENGTH-MISMATCH` | RFC 9113 8.1.1 | Malformed: `400` + `PROTOCOL_ERROR` (or `PROTOCOL_ERROR` after app dispatch) when `DATA` length != `content-length`. | `test/http2/test_connection_errors.rb`: `test_content_length_against_the_data_frames`; `test/integration/test_h2spec.rb` | None. |
| `REQUEST-CONNECT` | RFC 9113 8.5, RFC 8441 section 4 | Malformed: `400` + `PROTOCOL_ERROR` on invalid plain or extended `CONNECT` pseudo-headers, or `:protocol` on non-`CONNECT`. | `test/http2/test_request_fields.rb`: `test_connect`; `test/integration/test_h2spec.rb` | None. |
| `REQUEST-CONNECT-PLAIN` | RFC 9113 8.5, RFC 9110 15.6.2 | `501` for a valid plain proxy tunnel request. | `test_connect`, `test_origin_policy_on_the_wire` | Extended `CONNECT` is tested separately. |
| `REQUEST-TRAILER-PSEUDO` | RFC 9113 8.1 | Malformed: `RST_STREAM(PROTOCOL_ERROR)` on a pseudo-header in trailers. | `test/http2/test_request_fields.rb`: `test_trailers`; `test/http2/test_connection_errors.rb`: `test_trailer_errors` | None. |
| `REQUEST-TRAILER-FIELD` | RFC 9110 6.5.1 (Tana denylist) | Malformed: `RST_STREAM(PROTOCOL_ERROR)` on framing, routing, auth, proxy (`x-forwarded-*`), or content-processing fields in trailers. | `test/http2/test_request_fields.rb`: `test_fragment_and_sensitive_trailers` | Shared with HTTP/1.1 chunked trailers (`lib/tana/http1/chunked.rb`). |
