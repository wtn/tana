# Request field policy

`Tana::HTTP2::RequestFields` validates decoded HTTP/2 and translated HTTP/1.x request heads (`check`) and trailers (`check_trailers`) against RFC 9110, RFC 9112, RFC 9113, RFC 3986, RFC 8441, WHATWG Fetch, and WHATWG URL. Captures in `test/captures/` use curl 8, HAProxy 3, nginx 1.31, and Chrome 158.

When validation fails, `Tana::HTTP2::Connection` sends `:status 400` (or `501` for plain `CONNECT`) with the rule id whenever send window permits, then resets the stream: malformed requests (`RequestFields.malformed? == true`) send `RST_STREAM` (`PROTOCOL_ERROR`) as required by RFC 9113 8.1.1 (avoiding opaque `502` errors behind proxies), whereas Tana's narrower rejections reset unfinished streams with `NO_ERROR`.

## Malformed request rules (`400` + `PROTOCOL_ERROR`)

| Rule id | Section | Condition |
|---|---|---|
| `REQUEST-METHOD` | RFC 9110 9.1 | Empty or non-token `:method`. |
| `REQUEST-SCHEME` | RFC 9113 8.3.1 (narrowed) | `:scheme` is neither `http` nor `https`. |
| `REQUEST-FIELD-NAME` | RFC 9113 8.2.1 | Empty name, uppercase ASCII, non-token byte, or `:` after byte 0. |
| `REQUEST-FIELD-VALUE` | RFC 9113 8.2.1, RFC 9110 5.5 | Control byte (`0x00-0x1f` except HTAB, or `0x7f`); `obs-text` (`0x80-0xff`) is permitted. |
| `REQUEST-FIELD-WHITESPACE` | RFC 9113 8.2.1 | Leading or trailing SP or HTAB (catches nginx-forwarded padded HTTP/2 values in `nginx-repeat.txt`). |
| `REQUEST-CONNECTION-FIELD` | RFC 9113 8.2.2 | Presence of `connection`, `keep-alive`, `proxy-connection`, `transfer-encoding`, or `upgrade`. |
| `REQUEST-TE` | RFC 9113 8.2.2 | `te` value other than `trailers`. |
| `REQUEST-PSEUDO-UNKNOWN` | RFC 9113 8.3 | Unrecognized or response-only (`:status`) pseudo-header. |
| `REQUEST-PSEUDO-ORDER` | RFC 9113 8.3 | Pseudo-header appears after a regular header. |
| `FIELDS-PSEUDO-REPEATED` | RFC 9113 8.3 | Duplicate pseudo-header. |
| `REQUEST-PSEUDO-MISSING` | RFC 9113 8.3.1 | Missing `:method`, or missing `:scheme` or `:path` on non-`CONNECT` requests. |
| `REQUEST-PATH-EMPTY` | RFC 9113 8.3.1 | Empty `:path`. |
| `REQUEST-AUTHORITY-USERINFO` | RFC 9113 8.3.1 | `@` inside `:authority` or `host`. |
| `REQUEST-HOST-MISMATCH` | [RFC 9113 §8.3.1](https://www.rfc-editor.org/rfc/rfc9113.html#section-8.3.1) | `:authority` and `host` differ after ASCII case folding and default-port stripping. |
| `REQUEST-CONNECT` | RFC 9113 8.5, RFC 8441 4 | Invalid pseudo-header combination for plain or extended `CONNECT`, or `:protocol` on non-`CONNECT`. |
| `REQUEST-TRAILER-PSEUDO` | RFC 9113 8.1 | Pseudo-header inside trailers (`RST_STREAM(PROTOCOL_ERROR)`). |
| `REQUEST-TRAILER-FIELD` | RFC 9110 6.5.1 (Tana denylist) | Framing, routing, auth, proxy (`x-forwarded-*`), or content-processing field in HTTP/2 or HTTP/1.1 trailers (`RST_STREAM(PROTOCOL_ERROR)`). |
| `REQUEST-CONTENT-LENGTH-MISMATCH` | RFC 9113 8.1.1 | Received `DATA` bytes disagree with `content-length` (enforced by `HTTP2::Connection`). |

## Narrower rules (`400` + `NO_ERROR`) and plain `CONNECT` (`501`)

| Rule id | Section | Condition and rationale |
|---|---|---|
| `FIELDS-SINGLETON-REPEATED` | RFC 9112 3.2, RFC 9110 8.3 & 8.6, WHATWG Fetch 2.2.2 | Duplicate `host`, `content-length`, or `content-type` ([fields.md](fields.md)). |
| `REQUEST-FIELD-UNDERSCORE` | Narrower than RFC 9110 5.6.2 & Fetch 2.2.2 | Field name contains `_`, preventing Rack `HTTP_X_FOO` collisions between `X-Foo` and `X_Foo` (matches nginx `underscores_in_headers off`; HAProxy forwards `_`). |
| `REQUEST-CONTENT-LENGTH` | RFC 9110 8.6, Fetch 2.2.2 | `content-length` is not 1–18 ASCII digits (64-bit signed integer bound). |
| `REQUEST-PATH-FORM` | RFC 9113 8.3.1, RFC 3986 3.3–3.5 | `:path` is not origin-form `/` (or `OPTIONS *`), or contains `#` or bytes `< 0x21` or `>= 0x7f` (requires percent-encoded non-ASCII). |
| `REQUEST-HOST-MISSING` | RFC 9113 8.3.1, RFC 9112 3.2 | Both `:authority` and `host` are absent. Exact matches on `Config#health_path` are exempt so default HAProxy `http-check` probes without `Host` succeed. |
| `REQUEST-AUTHORITY-SYNTAX` | RFC 9110 7.2, RFC 3986 3.2.2–3.2.3, WHATWG URL 3.5 | Host is not `[A-Za-z0-9._-]+` or bracketed IPv6 (no zone id or `IPvFuture`) with optional port `0..65535` (closes `rack-proof` `HTTP-HOST-INVALID` / `Host:[]`). |
| `REQUEST-CONNECT-PLAIN` | [RFC 9110 §15.6.2](https://www.rfc-editor.org/rfc/rfc9110.html#section-15.6.2) | Valid plain `CONNECT` returns `501` (+ `NO_ERROR`) because Tana does not act as a forward proxy. |

## Test coverage matrix

| Rule id | Automated tests | Notes / gaps |
|---|---|---|
| `FIELDS-NAME`, `FIELDS-VALUE` | `test/test_fields.rb`: `test_add_and_set_check_the_name_and_the_value`, `test_add_and_set_store_the_name_in_lowercase` | App-added headers. |
| `FIELDS-PSEUDO-REPEATED` | `test/test_fields.rb`; `test/http2/test_request_fields.rb`: `test_pseudo_header_fields`; `test_h2spec.rb` | None. |
| `FIELDS-SINGLETON-REPEATED` | `test/test_fields.rb`; `test/http2/test_request_fields.rb`: `test_content_length`, `test_authority_and_host`, `test_captures` | Stricter than RFC 9110 8.3 on `content-type`. |
| `REQUEST-METHOD`, `REQUEST-SCHEME` | `test/http2/test_request_fields.rb`: `test_method_and_scheme_syntax` | Excludes non-HTTP schemes. |
| `REQUEST-FIELD-NAME` | `test_field_names`; `test_security_hardening.rb`; `test_h2spec.rb` | None. |
| `REQUEST-FIELD-UNDERSCORE` | `test_field_names`, `test_malformed_rules_and_narrower_rules`, `test_captures` | Browser `fetch()` allows `_` in custom headers if sent. |
| `REQUEST-FIELD-VALUE`, `REQUEST-FIELD-WHITESPACE` | `test_field_values`, `test_captures`; `test_server_hardening.rb` | `obs-text` allowed. |
| `REQUEST-CONNECTION-FIELD`, `REQUEST-TE` | `test_connection_specific_fields`; `test_h2spec.rb` | None. |
| `REQUEST-PSEUDO-UNKNOWN`, `REQUEST-PSEUDO-ORDER`, `REQUEST-PSEUDO-MISSING` | `test_pseudo_header_fields`; `test_h2spec.rb` | None. |
| `REQUEST-PATH-EMPTY`, `REQUEST-PATH-FORM` | `test_path`, `test_path_requires_percent_encoded_non_ascii`, `test_captures`, `test_origin_policy_on_the_wire`; `test_h2spec.rb` | Shared across HTTP/1.1 and HTTP/2. |
| `REQUEST-HOST-MISSING`, `REQUEST-HOST-MISMATCH` | `test_pseudo_header_fields`, `test_health_path_passes_with_no_host`, `test_origin_equivalence`, `test_origin_policy_on_the_wire`; `test_rack_proof.rb`; `test_server_proxies.rb` | IPv6 host comparison preserves literal spelling ([RFC 9110 §4.2.3](https://www.rfc-editor.org/rfc/rfc9110.html#section-4.2.3)). |
| `REQUEST-AUTHORITY-USERINFO`, `REQUEST-AUTHORITY-SYNTAX` | `test_authority_syntax`, `test_authority_and_host`; `test_rack_proof.rb` | IPv4 octets pass as `reg-name` without `0..255` range checks. |
| `REQUEST-CONTENT-LENGTH`, `REQUEST-CONTENT-LENGTH-MISMATCH` | `test_content_length`; `test_connection_errors.rb`: `test_content_length_against_the_data_frames`; `test_h2spec.rb` | None. |
| `REQUEST-CONNECT`, `REQUEST-CONNECT-PLAIN` | `test_connect`, `test_origin_policy_on_the_wire`; `test_h2spec.rb` | Extended `CONNECT` covered in [websocket.md](websocket.md). |
| `REQUEST-TRAILER-PSEUDO`, `REQUEST-TRAILER-FIELD` | `test_trailers`, `test_fragment_and_sensitive_trailers`; `test_connection_errors.rb` | Shared with HTTP/1.1 chunked trailers. |
