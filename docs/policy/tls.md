# TLS policy

This document covers the rules and choices of the TLS listener (`lib/tana/server/tls.rb`, `tls/listener.rb`, and `tls/socket.rb`), compared against RFC 9113 (sections 3.2 and 9.2) and RFC 7301 (section 3.2). Tana does not implement TLS itself; it relies on the `openssl` gem on CRuby and the `openssl` package on Spinel, both backed by the system `libssl`.

## Rules of the RFCs as written

| Rule | Section | What Tana does |
|---|---|---|
| "HTTP/2 over TLS uses the 'h2' protocol identifier." | RFC 9113 3.2 | `Tana::Server::TLS.context` calls `TLS.alpn(context)` to negotiate `h2` from the client's ALPN offer on both CRuby and Spinel. |
| "In the event that the server supports no protocols that the client advertises, then the server SHALL respond with a fatal 'no_application_protocol' alert." | RFC 7301 3.2 | An ALPN offer containing neither `h2` nor `http/1.1` aborts the handshake: the callback raises and increments `tls.handshake_failed` by 1. |
| "Once TLS negotiation is complete, both the client and the server MUST send a connection preface." | RFC 9113 3.2 | Once the handshake finishes, the session follows the same preface handling as a cleartext connection. |
| TLS 1.2: compression and renegotiation disabled, and Appendix A cipher suites prohibited. | RFC 9113 9.2.1, 9.2.2 | Not applicable, because the listener accepts TLS 1.3 only. |

## Parity with cleartext listeners

A TLS listener closes a connection if the first bytes conflict with the negotiated ALPN protocol. Without ALPN, Tana uses the same protocol detection as a cleartext listener (`docs/policy/http1.md`): HTTP/2, HTTP/1.1 (or WebSocket upgrades when enabled), and 426 for disallowed HTTP/1.x requests. When explicit protocol flags are set, ALPN selects only enabled protocols and rejects non-overlapping offers. By default, however, ALPN accepts `http/1.1` for clients that do not offer `h2`, so those clients receive a readable 426 response after the handshake succeeds (`test_curl_with_http1_alone_gets_a_426`, `test_http1_request_over_tls_gets_a_426`, `test_websocket_upgrade_over_tls`).

## Narrower than the RFCs

* Tana requires TLS 1.3 (`min_version` is `TLS1_3_VERSION`). Although RFC 9113 9.2 permits TLS 1.2 under the constraints of sections 9.2.1 and 9.2.2, requiring TLS 1.3 avoids needing checks for TLS compression, renegotiation, and disallowed cipher suites. TLS 1.2 clients fail during the handshake (`test_tls_1_2_is_refused`).

## Wider than the RFCs

* A client that omits the ALPN extension is served as HTTP/2 with prior knowledge. RFC 9113 3.2 says clients use TLS with ALPN, without specifying how a server must handle a missing extension. For example, HAProxy configured with `proto h2` on an `ssl` server line omits ALPN (`test_haproxy_backend_with_proto_h2_and_no_alpn`). Non-preface bytes are handled the same way as on a cleartext listener.

## Choices

| Rule id or setting | Choice |
|---|---|
| `TLS-CERTIFICATE` | `Tana::Server::TLS.context(certificates, key)` raises when the PEM input contains no certificate or a certificate missing its end line. The first certificate is the server certificate, and subsequent certificates are sent as its chain. |
| Handshake limits | Each listener allows up to `max_handshakes` concurrent handshakes (default 256) and `max_handshakes_per_address` per TCP peer (default 32; 0 disables the per-peer limit). Refusals increment `refused.handshake`, and handshakes share `preface_timeout` as their deadline. |
| Serialized TLS calls | The reader, writer, and application threads share a single TLS connection. `Tana::Server::TLS::Socket` performs non-blocking reads and writes while holding a mutex, releasing the mutex while waiting on the underlying TCP socket. On CRuby the GVL already serializes calls, so the mutex exists for Spinel builds where threads run in parallel (its overhead has not been benchmarked). |
| Connection close | Because TLS does not support TCP-style half-close, after sending `GOAWAY` on a connection error the server keeps its write side open for up to `linger_timeout` while waiting for the peer to close, and then closes. `close` sends `close_notify` when the socket accepts it, and any TLS read error terminates the connection. |
| `hop_scheme` | `Tana::Request#hop_scheme` (and the Rack adapter's `rack.url_scheme`) defaults to `https` on a TLS listener. |
| Client certificates | Not requested by default. |
| Session resumption and 0-RTT | Listeners configured with SNI disable session reuse to keep tickets isolated between hosts. Tana always completes the handshake before dispatching requests and sets the early-data limit to 0 whenever the binding exposes `max_early_data=`. On CRuby, `test_tls13_ticket_disallows_early_data` verifies that TLS 1.3 session tickets advertise zero bytes of early data. |
| Key updates | `test_tls13_peer_key_update` tests bidirectional peer-requested `KeyUpdate` messages and HTTP responses using OpenSSL `s_client -adv`. If a TLS write returns `:wait_readable`, Tana waits for socket readability before retrying the pending bytes. |

## TLS upstreams

`test/integration/test_tls.rb` tests nginx and Caddy against a dual-protocol TLS listener. Both proxies verify the `localhost` certificate against the test CA, pass through HTTPS and the upstream HTTP version for both HTTP/1.1 and HTTP/2, and relay a 300,000-byte response. When configured with a mismatched CA, a fresh proxy fails certificate verification and returns 502.

## Spinel

`test/spinel/server_tls.rb` compiles the TLS listener under Spinel and verifies TLS 1.3 with ALPN `h2` negotiation, clients without ALPN, and rejection of unsupported ALPN offers, matching CRuby's output (enabled once `matz/spinel#14851` added ALPN support to Spinel's `openssl` package).

* `Tana::Server::TLS.alpn` lives in `lib/tana/server/tls.rb` and is called by `Tana::Server::TLS.context` on both CRuby and Spinel.
* Including a TLS listener widens the `Session` socket slot to hold two socket types (`test/spinel/report.rb`).

## PROXY protocol v2

When `proxy_protocol: true` is enabled, the immediate TCP peer must match a trusted network in `config.proxy` before the listener reads the PROXY header. If no trust configuration is provided, connections are rejected. The PROXY header read and TLS handshake share a single deadline.

* `PROXY-V2` rejects malformed or truncated headers; invalid headers and untrusted peers increment `tls.proxy_v2_failed`.
* `PROXY-V2-TIMEOUT` terminates header reads that exceed the deadline.

## Unverified

* No browsers have been tested directly against the TLS listener, since browsers require installing the test CA into the trust store.
* The overhead of the handshake thread and socket mutex has not been measured on CRuby or Spinel.
* RFC 9113 9.2 states that TLS implementations must support SNI; the default single-certificate listener does not inspect the server name.
