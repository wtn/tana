# Forwarded and X-Forwarded-For policy

`Tana::FieldValue::Forwarded` and `Tana::FieldValue::XForwardedFor` parse comma-joined forwarding headers from `Tana::Fields` against RFC 7239, RFC 9110, and RFC 3986. Because the immediate proxy appends its entry last, Tana walks elements from right to left. Malformed headers from a trusted proxy return `400` with the rule id, while forwarding headers from untrusted peers are ignored. Captures in `test/captures/` use curl 8, HAProxy 3, and nginx 1.31.

## Rules of RFC 7239 and RFC 9110 as written

| Rule id | Section | Condition | Response |
|---|---|---|---|
| `FORWARDED-SYNTAX` | RFC 7239 4, RFC 9110 5.6.2 | Missing parameter token, `=`, or value; invalid delimiter after value or element; or SP/HTAB adjacent to `=` or `;`. | 400 |
| `FORWARDED-QUOTED-STRING` | RFC 9110 5.6.4 | Unclosed quote, or control byte (`0x00-0x08`, `0x0a-0x1f`, `0x7f`) inside quotes. | 400 |
| `FORWARDED-REPEATED` | RFC 7239 4 | Duplicate `for`, `by`, `proto`, or `host` within one element (case-insensitive). | 400 |
| `FORWARDED-UNQUOTED` | RFC 7239 6 | Unquoted value containing `:`, `[`, or `]` (catches unquoted IPv6 addresses and host:port pairs). | 400 |
| `FORWARDED-NODE` | RFC 7239 6 | `for` or `by` does not match `nodename [ ":" node-port ]` (IPv4, bracketed IPv6, `unknown`, or obfuscated `_` token, with 1–5 digit or obfuscated port). | 400 |

## Narrower and wider rules for `Forwarded`

| Rule id | Section narrowed | Condition | Response |
|---|---|---|---|
| `FORWARDED-LENGTH` | Tana limit | Joined header exceeds 2,048 bytes. | 400 |
| `FORWARDED-ELEMENTS` | Tana limit | More than 16 elements. | 400 |
| `FORWARDED-EMPTY-ELEMENT` | RFC 9110 5.6.1.2 | More than 16 empty list elements (up to 16 empty elements are ignored). | 400 |
| `FORWARDED-EMPTY-PAIR` | RFC 7239 4 | Empty `;`-separated pair (`for=192.0.2.1;` or `a=1;;b=2`). | 400 |
| `FORWARDED-QUOTED-PAIR` | RFC 9110 5.6.4 | Backslash inside a quoted-string. | 400 |
| `FORWARDED-OBS-TEXT` | RFC 9110 5.6.4 | Byte in `0x80-0xff` inside a quoted-string. | 400 |
| `FORWARDED-PROTO` | RFC 7239 5.4 | `proto` is not lowercase `http` or `https`. | 400 |
| `FORWARDED-HOST` | RFC 7239 5.3, RFC 3986 3.2.2–3.2.3 | `host` is not a non-empty `reg-name` or bracketed IPv6 with optional `:` and 1–5 digit port (rejects empty hosts, `IPvFuture`, and empty ports). | 400 |

HAProxy (`proto=http;host="127.0.0.1:47381";for=127.0.0.1`) and nginx (`for=127.0.0.1;proto=http;host="127.0.0.1:47382"`) emit lowercase schemes, quote `host:port`, and never use empty pairs or backslash escapes. Conversely, Tana checks slightly less than RFC 7239 in two respects: duplicate unknown extension parameters are syntax-checked and discarded without duplicate tracking, and 5-digit ports above `65535` (or `0`) pass `1*5DIGIT`. `for_address` strips brackets and ports and returns `nil` for `unknown` or obfuscated nodes.

### Known nginx configuration pitfall

The common snippet `proxy_set_header Forwarded "for=$remote_addr;proto=$scheme"` emits unquoted `for=::1` for IPv6 peers, violating RFC 7239 section 6 and triggering `400` (`FORWARDED-UNQUOTED`). Use the `map` block in `examples/nginx.conf` to format IPv6 addresses as `for="[::1]"`.

## Trusted proxy configuration

| Rule id | Condition | Result |
|---|---|---|
| `PROXY-ADDRESS` | `Tana::Server::Proxy.new` receives an invalid IPv4/IPv6 address or CIDR prefix (out-of-range prefix, zone id, brackets, hostname, leading-zero IPv4 octet, or IPv4-mapped prefix `< 96`). | Raises `Tana::Error` at configuration time |

`Tana::Server::Networks` compiles networks into four 32-bit words for bitwise matching and normalizes IPv4-mapped IPv6 addresses (`::ffff:192.0.2.0/120` matches `192.0.2.0/24`). `unknown` and obfuscated nodes are never trusted.

## `X-Forwarded-For`

Following RFC 7239 7.4 and RFC 9110 5.6.1.1, `X-Forwarded-For` must be a comma-separated list of bare IPv4 or IPv6 addresses (RFC 3986 3.2.2):

| Rule id | Condition | Response |
|---|---|---|
| `XFF-LENGTH` | Joined header exceeds 2,048 bytes. | 400 |
| `XFF-ELEMENTS` | More than 16 elements. | 400 |
| `XFF-EMPTY-ELEMENT` | Empty header or empty list element. | 400 |
| `XFF-ADDRESS` | Element is not a bare IPv4 or IPv6 address (rejects `ip:port`, `[::1]`, zone ids, `unknown`, hostnames, and `_` tokens). | 400 |

## Unverified

* Direct IPv6 proxy captures in Tana's own `test/captures/` suite (current IPv6 fixtures come from boxcar captures and live `test_server_proxies.rb` runs).
* How HAProxy and nginx forward client-supplied empty `Forwarded` headers or trailing delimiters, and how proxies such as Azure Application Gateway (`ip:port`) or Squid (`unknown`) interact with `XFF-ADDRESS`.
* Production sizing for the 16-element and 2,048-byte limits.
