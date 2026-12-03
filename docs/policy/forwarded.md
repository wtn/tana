# Forwarded and X-Forwarded-For policy

This document covers the rules of `Tana::FieldValue::Forwarded` and `Tana::FieldValue::XForwardedFor`, compared against RFC 7239, RFC 9110, and RFC 3986. When `parse` raises a `Tana::Error`, it carries one of the rule ids below. Both parsers take the comma-joined value of the corresponding fields as returned by `Tana::Fields`. Because the proxy immediately in front of Tana appends its element last, the server walks elements from right to left. Capture files in `test/captures/` were recorded using curl 8, HAProxy 3, and nginx 1.31.

When a request arrives from a trusted proxy with a malformed `Forwarded` or `X-Forwarded-For` header, the server responds with `:status 400` and the rule id. Forwarding headers from untrusted peers are ignored.

## Rules of RFC 7239 and RFC 9110 as written

| Rule id | Section | Condition | Response |
|---|---|---|---|
| `FORWARDED-SYNTAX` | RFC 7239 section 4, RFC 9110 5.6.2 | A pair is missing a token before `=`, missing `=`, or missing a value; a byte other than `;`, `,`, SP, or HTAB follows a value; or an element is followed by a byte other than `,`. SP or HTAB adjacent to `=` or `;` also fails this rule, because the grammar allows whitespace only around list commas. | 400 |
| `FORWARDED-QUOTED-STRING` | RFC 9110 5.6.4 | A quoted-string is missing a closing quote, or contains a byte in `0x00-0x08`, `0x0a-0x1f`, or `0x7f`. | 400 |
| `FORWARDED-REPEATED` | RFC 7239 section 4 | `for`, `by`, `proto`, or `host` appears more than once in the same element (parameter names are compared case-insensitively). | 400 |
| `FORWARDED-UNQUOTED` | RFC 7239 section 6 | An unquoted value is followed by `:`, `[`, or `]`. This catches unquoted IPv6 nodes, nodes with ports, and hosts with ports. | 400 |
| `FORWARDED-NODE` | RFC 7239 section 6 | The value of `for` or `by` does not match `nodename [ ":" node-port ]`, where `nodename` is an IPv4 address, a bracketed IPv6 address, `unknown` (case-insensitive), or an obfuscated identifier, and `node-port` is 1 to 5 digits or an obfuscated identifier. | 400 |

## Narrower than RFC 7239

| Rule id | Section narrowed | Condition | Response |
|---|---|---|---|
| `FORWARDED-LENGTH` | none (Tana limit) | The joined value exceeds 2048 bytes. | 400 |
| `FORWARDED-ELEMENTS` | none (Tana limit) | The joined value has more than 16 elements. | 400 |
| `FORWARDED-EMPTY-ELEMENT` | RFC 9110 5.6.1.2 | The value has more than 16 empty list elements. Up to 16 empty list elements (such as `a,,b`, leading or trailing commas, or a blank value) are ignored. | 400 |
| `FORWARDED-EMPTY-PAIR` | RFC 7239 section 4 | An element contains an empty pair (such as `for=192.0.2.1;`, `;for=192.0.2.1`, or `a=1;;b=2`). | 400 |
| `FORWARDED-QUOTED-PAIR` | RFC 9110 5.6.4 | A quoted-string contains a backslash. | 400 |
| `FORWARDED-OBS-TEXT` | RFC 9110 5.6.4 | A quoted-string contains a byte in `0x80-0xff`. | 400 |
| `FORWARDED-PROTO` | RFC 7239 section 5.4 | The value of `proto` is not lowercase `http` or `https`. | 400 |
| `FORWARDED-HOST` | RFC 7239 section 5.3, RFC 9110 7.2, RFC 3986 3.2.2 and 3.2.3 | The value of `host` is not a bracketed IPv6 address or a non-empty `reg-name`, optionally followed by `:` and a 1- to 5-digit port. | 400 |

The reasons and evidence for these narrowings are as follows:

* For empty list elements, RFC 9110 5.6.1.1 states that senders must not generate them, while 5.6.1.2 tells recipients to ignore a reasonable number. Tana ignores up to 16 empty elements (matching boxcar). None of the HAProxy or nginx captures (`*-plain.txt`, `*-bare.txt`, `*-resize.txt`, `*-table-size-0.txt`) contain empty elements.
* Although the RFC grammar (`[ forwarded-pair ] *( ";" [ forwarded-pair ] )`) permits empty pairs, HAProxy writes `proto=http;host="127.0.0.1:47381";for=127.0.0.1` and nginx writes `for=127.0.0.1;proto=http;host="127.0.0.1:47382"`, with no empty pairs.
* Captured proxies quote hosts with ports and never emit backslashes. Because valid nodes and hosts cannot contain `"` or `\`, there is no reason to support backslash escapes, and Tana returns the bytes between quotes without unescaping.
* For `proto`, RFC 7239 5.4 permits any URI scheme name, and RFC 3986 compares schemes case-insensitively. Both captured proxies write lowercase `proto=http`, and Tana only needs to distinguish `http` from `https`.
* For `host`, RFC 3986 3.2.2 permits empty `reg-name` values and `IPvFuture` literals, and 3.2.3 permits empty ports and ports longer than 5 digits. Tana rejects all four. IPv4 addresses pass as `reg-name`, and 5-digit ports above 65535 are accepted by this parser. The captures show `host="127.0.0.1:47381"` and `host="127.0.0.1:47382"`.
* The 16-element and 2048-byte limits match boxcar. Captured values contain a single element of 46 or 47 bytes.

There are also two areas where Tana checks less than RFC 7239 specifies:

* Extension parameters (any name other than `for`, `by`, `proto`, or `host`) are validated as `token "=" ( token / quoted-string )` and discarded. Duplicate extension parameters within an element are allowed, even though RFC 7239 section 4 prohibits duplicate parameters.
* A node port of `0` or `99999` is accepted, matching the `1*5DIGIT` grammar.

`for_address` returns the IP address from a `for` node with brackets and ports stripped, or `nil` for `unknown` and obfuscated identifiers. Letter casing in IPv6 addresses is preserved as received.

## A known sender that the rules refuse

A common nginx configuration recipe (`proxy_set_header Forwarded "for=$remote_addr;proto=$scheme"`) produces `for=::1` for IPv6 clients, omitting both brackets and quotes. RFC 7239 section 6 requires IPv6 addresses to be enclosed in brackets and therefore quoted. Tana refuses the unquoted value and returns 400 (`TestServerProxiesIPv6#test_behind_nginx` in `test/integration/test_server_proxies.rb` fails with that recipe). `examples/nginx.conf` shows a `map` block that formats IPv6 clients as `for="[::1]"` and IPv4 clients as `for=192.0.2.1`, which passes the test.

## Trusted proxy configuration

| Rule id | Condition | Result |
|---|---|---|
| `PROXY-ADDRESS` | An entry passed to `Tana::Server::Proxy.new` is not a valid IPv4 address, IPv6 address, or CIDR prefix (`10.0.0.0/8`, `2001:db8::/32`). This includes prefix lengths larger than the address width, zone ids, brackets, hostnames, IPv4 octets with leading zeros, or IPv4-mapped prefixes shorter than 96 bits. | Raises `Tana::Error` when configured |

`Tana::Server::Networks` parses each entry once into four 32-bit words plus a prefix length and matches addresses bitwise. IPv4-mapped IPv6 addresses (such as `::ffff:192.0.2.1`) are normalized to their corresponding IPv4 addresses for both configured networks and incoming addresses, with mapped prefixes accounting for the 96 fixed bits (so `::ffff:192.0.2.0/120` equals `192.0.2.0/24`). Otherwise, IPv4 and IPv6 addresses never match each other. Non-address values such as `unknown` or obfuscated identifiers are treated as untrusted. The IPv6 address grammar follows RFC 4291 section 2.2 (eight groups, at most one `::`, optional dotted IPv4 tail).

## X-Forwarded-For

No RFC formally defines `X-Forwarded-For`. RFC 7239 section 7.4 provides the example `X-Forwarded-For: 192.0.2.43, 2001:db8:cafe::17` and notes that IPv6 addresses "may not be quoted in X-Forwarded-For and may not be enclosed by square brackets." Tana accepts a comma-separated list with optional SP and HTAB around commas (following RFC 9110 5.6.1.1), where each element is an IPv4 or IPv6 address per RFC 3986 3.2.2.

| Rule id | Condition | Response |
|---|---|---|
| `XFF-LENGTH` | The joined value exceeds 2048 bytes. | 400 |
| `XFF-ELEMENTS` | The joined value has more than 16 elements. | 400 |
| `XFF-EMPTY-ELEMENT` | The value is empty or contains an empty list element. | 400 |
| `XFF-ADDRESS` | An element is not a bare IPv4 or IPv6 address. Addresses with ports (`192.0.2.1:8080`), bracketed IPv6 addresses, IPv6 zone ids, `unknown`, hostnames, and obfuscated identifiers all fail this rule. | 400 |

In `curl-repeat.txt`, `haproxy-repeat.txt`, and `nginx-repeat.txt`, two `x-forwarded-for` headers (`192.0.2.1` and `198.51.100.2`) sent by the test script are forwarded unchanged by HAProxy and nginx. Those capture configs do not append the proxy's own address to `x-forwarded-for`.

## Unverified

* The IPv6 examples `for="[::1]"` and `host="[::1]:8081"` come from earlier boxcar captures with HAProxy 3 and nginx 1.31 (referenced in `test/field_value/test_forwarded.rb`); Tana's own capture files only include IPv4 clients.
* It is unverified what HAProxy and nginx forward when a client sends an empty `Forwarded` header, a trailing comma, or a trailing `;`. If a proxy forwards such input and appends its own element, Tana will reject the request with 400 under `FORWARDED-EMPTY-ELEMENT` or `FORWARDED-EMPTY-PAIR`.
* It is unverified whether any current proxy writes uppercase `proto`, quoted-pairs, or `host` values outside `reg-name`.
* Some proxies reportedly produce `X-Forwarded-For` elements that `XFF-ADDRESS` rejects (for example, Azure Application Gateway appending `address:port`, or Squid writing `unknown` when hiding client addresses), though this has not been checked against current documentation or captures.
* The exact IPv6 output format of HAProxy `option forwardfor` and nginx `$proxy_add_x_forwarded_for` has not been captured locally (both are expected to write bare addresses without brackets).
* WHATWG Fetch does not specify rules for `Forwarded` or `X-Forwarded-For`, and no client standard was reviewed for them.
* The limits of 16 elements and 2048 bytes are not backed by production measurements.
