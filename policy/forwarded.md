# Forwarded and X-Forwarded-For policy

The rules of `Tana::FieldValue::Forwarded` and `Tana::FieldValue::XForwardedFor`. A `Tana::Error` from `parse` carries the rule id of one entry below. The parsers take the comma-joined value of the fields with that name, as `Tana::Fields` returns it. The proxy in front of Tana adds its element last, so the server reads the elements from the right. The capture files are in `test/captures/` (curl 8.7.1, HAProxy 3.5.0, nginx 1.31.10, recorded on 2026-12-03). The text of RFC 7239, RFC 9110 and RFC 3986 was compared on 2026-12-03.

The intended response for each rule id is `:status 400` when the field comes from a trusted proxy. The server step decides the response and whether a field from an untrusted peer is parsed. Neither parser has a `status` method.

## Rules of RFC 7239 and RFC 9110 as written

| Rule id | Section | Condition | Response |
|---|---|---|---|
| `FORWARDED-SYNTAX` | RFC 7239 section 4, RFC 9110 5.6.2 | A pair has no token before `=`, no `=`, or no value; a byte other than `;`, `,`, SP or HTAB follows a value; an element is followed by a byte other than `,`. SP or HTAB next to `=` or `;` is in this rule, because the grammar has whitespace only around the comma of the list. | 400 (intended) |
| `FORWARDED-QUOTED-STRING` | RFC 9110 5.6.4 | A quoted-string has no closing quote, or has a byte in 0x00-0x08, 0x0a-0x1f or 0x7f. | 400 (intended) |
| `FORWARDED-REPEATED` | RFC 7239 section 4 | `for`, `by`, `proto` or `host` occurs twice in one element. Parameter names are compared without case. | 400 (intended) |
| `FORWARDED-UNQUOTED` | RFC 7239 section 6 | A value outside a quoted-string is followed by `:`, `[` or `]`. An IPv6 node, a node with a port and a host with a port are in this rule. | 400 (intended) |
| `FORWARDED-NODE` | RFC 7239 section 6 | The value of `for` or `by` is not `nodename [ ":" node-port ]`, where nodename is an IPv4address, an IPv6address in brackets, `unknown` (compared without case, as ABNF literals are) or an obfuscated identifier, and node-port is 1 to 5 digits or an obfuscated identifier. | 400 (intended) |

## Narrower than RFC 7239

| Rule id | Section narrowed | Condition | Response |
|---|---|---|---|
| `FORWARDED-LENGTH` | none (Tana limit) | The joined value is longer than 2048 bytes. | 400 (intended) |
| `FORWARDED-ELEMENTS` | none (Tana limit) | The joined value has more than 16 elements. | 400 (intended) |
| `FORWARDED-EMPTY-ELEMENT` | RFC 9110 5.6.1.2 | The value has more than 16 empty list elements. Up to 16 empty list elements (`a,,b`, leading or trailing commas, blank value) are ignored. | 400 (intended) |
| `FORWARDED-EMPTY-PAIR` | RFC 7239 section 4 | An element has an empty pair (`for=192.0.2.1;`, `;for=192.0.2.1`, `a=1;;b=2`). | 400 (intended) |
| `FORWARDED-QUOTED-PAIR` | RFC 9110 5.6.4 | A quoted-string has a backslash. | 400 (intended) |
| `FORWARDED-OBS-TEXT` | RFC 9110 5.6.4 | A quoted-string has a byte in 0x80-0xff. | 400 (intended) |
| `FORWARDED-PROTO` | RFC 7239 section 5.4 | The value of `proto` is not `http` or `https` in lowercase. | 400 (intended) |
| `FORWARDED-HOST` | RFC 7239 section 5.3, RFC 9110 7.2, RFC 3986 3.2.2 and 3.2.3 | The value of `host` is not an IPv6address in brackets or a reg-name of one byte or more, followed by an optional `:` and a port of 1 to 5 digits. | 400 (intended) |

The narrowings and the evidence for each:

- Empty list elements. RFC 9110 5.6.1.1 says a sender must not generate empty list elements. RFC 9110 5.6.1.2 says a recipient must parse and ignore a reasonable number of empty list elements, and Tana ignores up to 16 empty list elements (matching boxcar). The `forwarded` values in `haproxy-plain.txt`, `haproxy-bare.txt`, `haproxy-resize.txt`, `haproxy-table-size-0.txt`, `nginx-plain.txt`, `nginx-bare.txt`, `nginx-resize.txt` and `nginx-table-size-0.txt` have no empty element.
- Empty pairs. The grammar `[ forwarded-pair ] *( ";" [ forwarded-pair ] )` permits an element with no pair and a `;` with no pair beside it. HAProxy writes `proto=http;host="127.0.0.1:47381";for=127.0.0.1` and the nginx config writes `for=127.0.0.1;proto=http;host="127.0.0.1:47382"` (same capture files), with no empty pair.
- quoted-pair and obs-text. The capture files have quotes around a host with a port and no backslash. A node or a host that passes the checks below has no `"` and no `\`, so a sender has no need for a quoted-pair. The readers return the bytes between the quotes with no unescaping.
- `proto`. RFC 7239 section 5.4 permits a URI scheme name, and RFC 3986 compares scheme names without case. Both proxies write `proto=http` in lowercase (same capture files). The server needs to tell `http` from `https` and has no use for a third scheme.
- `host`. RFC 3986 3.2.2 permits an empty reg-name and an `IPvFuture` literal, and RFC 3986 3.2.3 permits an empty port and a port of more than 5 digits. Tana accepts none of the four. An IPv4 address passes as a reg-name. A port above 65535 with 5 digits passes. The capture files have `host="127.0.0.1:47381"` and `host="127.0.0.1:47382"`.
- Limits. 16 elements and 2048 bytes are the limits of boxcar. The capture files have one element of 46 or 47 bytes.

Two points where Tana checks less than RFC 7239 states:

- An extension parameter (a name other than `for`, `by`, `proto` and `host`) is checked as `token "=" ( token / quoted-string )` and is not stored. An extension parameter that occurs twice in one element passes, although RFC 7239 section 4 says a parameter must not occur more than once.
- A node port of `0` or of `99999` passes, as the grammar `1*5DIGIT` permits.

`for_address` returns the IP address of a `for` node without brackets and port, and nil for `unknown` and for an obfuscated identifier. The letter case of an IPv6 address is returned as received.

## A known sender that the rules refuse

nginx with the common recipe `proxy_set_header Forwarded "for=$remote_addr;proto=$scheme"` writes `for=::1` for an IPv6 client: the address with no brackets and no quotes. RFC 7239 section 6 has an IPv6 address in brackets, and the brackets make the value a quoted-string. Tana refuses the value, and a malformed field from a trusted proxy is answered with a 400 (`test/integration/test_server_proxies.rb`, `TestServerProxiesIPv6#test_behind_nginx`, failed with the recipe). `examples/nginx.conf` has a `map` that writes `for="[::1]"` for an IPv6 client and `for=192.0.2.1` for an IPv4 client, and the test passes with the `map`.

## The list of trusted proxies

| Rule id | Condition | Result |
|---|---|---|
| `PROXY-ADDRESS` | An entry of the list given to `Tana::Server::Proxy.new` is no IPv4 address, no IPv6 address and no prefix of one (`10.0.0.0/8`, `2001:db8::/32`): a prefix length above the length of the address, a zone id, brackets, a host name, an IPv4 octet with a leading zero, or an IPv4-mapped prefix shorter than 96 bits. | `Tana::Error` when the setting is made |

`Tana::Server::Networks` parses each entry once into four 32-bit words and a prefix length, and tests an address by its bits. An IPv4-mapped IPv6 address (`::ffff:192.0.2.1`) is the IPv4 address in an entry and in an address under test, and a prefix of a mapped address counts its 96 fixed bits (`::ffff:192.0.2.0/120` is `192.0.2.0/24`). An IPv4 address and an IPv6 address are never equal otherwise. Text of the forwarded field that is no address (`unknown`, an obfuscated identifier) is outside the list. The grammar of an IPv6 address here is that of RFC 4291 section 2.2 as I recall it (eight groups, one `::`, a dotted IPv4 tail); the text of RFC 4291 was not read for this file.

## X-Forwarded-For

No RFC defines X-Forwarded-For. RFC 7239 section 7.4 gives the example `X-Forwarded-For: 192.0.2.43, 2001:db8:cafe::17` and says that IPv6 addresses "may not be quoted in X-Forwarded-For and may not be enclosed by square brackets". The sentence can be read as "are sometimes without brackets", so the RFC does not exclude a sender that writes brackets. The parser accepts a comma-separated list with optional SP and HTAB around each comma (the list form of RFC 9110 5.6.1.1), where each element is an IPv4address or an IPv6address of RFC 3986 3.2.2.

| Rule id | Condition | Response |
|---|---|---|
| `XFF-LENGTH` | The joined value is longer than 2048 bytes. | 400 (intended) |
| `XFF-ELEMENTS` | The joined value has more than 16 elements. | 400 (intended) |
| `XFF-EMPTY-ELEMENT` | The value is empty or has an empty list element. | 400 (intended) |
| `XFF-ADDRESS` | An element is not an IPv4address or an IPv6address. An address with a port (`192.0.2.1:8080`), an IPv6 address in brackets, an IPv6 zone id, `unknown`, a host name and an obfuscated identifier are in this rule. | 400 (intended) |

Evidence: `curl-repeat.txt`, `haproxy-repeat.txt` and `nginx-repeat.txt` carry two `x-forwarded-for` fields with the values `192.0.2.1` and `198.51.100.2`, which the driver script wrote. HAProxy and nginx forward the two fields unchanged. The capture configs do not make a proxy append its own address to `x-forwarded-for`.

## Unverified

- The IPv6 forms `for="[::1]"` and `host="[::1]:8081"` come from the boxcar captures of HAProxy 3.4.8 and nginx 1.31.10 (2026-11-25, quoted in `test/field_value/test_forwarded.rb`). The Tana capture files have IPv4 clients only.
- What HAProxy and nginx send to Tana when the client sends an empty `Forwarded` field, a `Forwarded` value with a trailing comma, or a value with a trailing `;`. If a proxy forwards such a value and appends its element, the request gets a 400 under `FORWARDED-EMPTY-ELEMENT` or `FORWARDED-EMPTY-PAIR`.
- Whether a current proxy writes `proto` in uppercase, a quoted-pair, or a host with a byte outside reg-name.
- Which senders write X-Forwarded-For elements that `XFF-ADDRESS` rejects. From memory and not checked against documentation or a capture: Azure Application Gateway appends `address:port`, and Squid writes `unknown` when configured to hide the client address.
- The format that HAProxy `option forwardfor` and nginx `$proxy_add_x_forwarded_for` write for an IPv6 client. The expectation is the address without brackets; there is no capture.
- No client standard was read. WHATWG Fetch has no rules for these two fields.
- The 400 response and the decision to parse a field only from a trusted proxy belong to the server step and are not implemented here.
- The limits of 16 elements and 2048 bytes have no measurement behind them.
