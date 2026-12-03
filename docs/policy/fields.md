# Fields policy

`Tana::Fields` and `Tana::Response` validate header storage, field combination, and response lifecycle rules against RFC 9110, RFC 9112, RFC 9113, and WHATWG Fetch. Captures in `test/captures/` (curl 8, HAProxy 3, nginx 1.31, and Chrome 158) are replayed by `test/test_captures.rb`.

Every field name maps to one of five policies in `Tana::HTTP2::FieldName`: `PSEUDO`, `SINGLETON`, `JOINED` (`cookie`), `SEPARATE` (`set-cookie`), or `LIST` (the default for unlisted names).

## Rules of RFC 9113 as written

* `FIELDS-PSEUDO-REPEATED`: duplicate pseudo-headers fail with a stream error (`PROTOCOL_ERROR`, RFC 9113 8.3 and 8.1.1). Unknown pseudo-headers are rejected earlier on first sight by `Tana::HTTP2::RequestFields.check` (`REQUEST-PSEUDO-UNKNOWN`).
* **Joined `cookie`:** repeated `cookie` headers are accepted and joined with `; ` on lookup (`Tana::Fields#[]`, RFC 9113 8.2.3), matching split HTTP/1.1 and combined HTTP/2 proxy forwarding (`haproxy-cookies.txt`, `nginx-cookies.txt`).
* **Separate `set-cookie`:** `Tana::Fields#[]` returns the first `set-cookie` value, while `#values` returns each header individually without comma-joining (RFC 9110 5.3).
* **Joined `LIST` fields:** repeated list headers are joined in order with `, ` (RFC 9110 5.3, WHATWG Fetch 2.2.2).
* `FIELDS-NAME` and `FIELDS-VALUE`: `Tana::Fields#add` and `#set` require valid RFC 9110 5.6.2 token names (forbidding pseudo-headers) and values free of NUL, CR, LF, and leading or trailing SP/HTAB (RFC 9113 8.2.1). ASCII `A`–`Z` in names are lowercased on storage and lookup, while non-ASCII bytes such as `\u212A` (Kelvin sign) raise `FIELDS-NAME`.

## Singleton repetition (`FIELDS-SINGLETON-REPEATED`)

Tana rejects duplicate `host`, `content-length`, or `content-type` fields (`400` on requests; `Tana::Error` on responses):

* RFC 9112 3.2 mandates `400` for duplicate `Host`, and RFC 9110 8.6 permits rejecting duplicate `Content-Length` even when identical. Rejecting duplicate `content-type` is stricter than RFC 9110 8.3.
* WHATWG Fetch 2.2.2 forbids script-set `Host` and `Content-Length` and merges `Headers#append` calls on `Content-Type`, so browsers never emit duplicate lines.
* Because HAProxy and nginx both forward duplicate `content-type` lines unchanged (`haproxy-repeat.txt`, `nginx-repeat.txt`), rejecting them prevents MIME confusion behind proxies.

## Rules of `Tana::Response`

Misusing `Tana::Response` raises `Tana::Error` in the application, which becomes a `500` response before the head is sent or `RST_STREAM` (`INTERNAL_ERROR`) afterwards:

| Rule id | Condition |
|---|---|
| `RESPONSE-CONNECTION-FIELD` | Response or trailers include `connection`, `keep-alive`, `proxy-connection`, `transfer-encoding`, or `upgrade` (RFC 9113 8.2.2). |
| `RESPONSE-CONTENT-LENGTH` | Bytes written do not match the application's `content-length` (RFC 9113 8.1.1). |
| `RESPONSE-STATUS` | Final status is outside `200..599`, or informational status is `101` or outside `100..199` (RFC 9113 8.6). |
| `RESPONSE-HEAD-SENT` | Status or headers are modified after the response head was sent. |
| `RESPONSE-FINISHED` | Body data is written after the response finished. |
| `FIELDS-SINGLETON-REPEATED` | `content-length`, `content-type`, or `host` is set more than once. |

Responses to `HEAD` and status `204`, `205`, or `304` carry no body (`write` discards bytes and `deliver` writes only the head): `204` strips `content-length`, `205` sets `content-length: 0`, and `304` preserves any application `content-length`.

Unsupported `expect` values receive `417` (`REQUEST-EXPECT`). Valid `expect: 100-continue` requests expecting a body receive an immediate `100` head before app dispatch unless `content-length` exceeds `Config#max_body_size` (which immediately returns `413`, `LIMIT-BODY`).

## Proxy capture notes

See [request_fields.md](request_fields.md) for the full request-field matrix covering observed proxy differences (`haproxy-plain.txt`, `nginx-plain.txt`, `haproxy-repeat.txt`, `nginx-repeat.txt`): HAProxy sending `host` without `:authority` and `:scheme https` on cleartext hops, HAProxy forwarding `_` in field names while nginx drops them, nginx preserving outer whitespace from HTTP/2 clients, and HAProxy dropping mismatched `host` headers where nginx returns `400`.
