# TLS policy

The choices of the TLS listener (`lib/tana/server/tls.rb`, `tls/listener.rb`, `tls/socket.rb`). Tana has no TLS code of its own: the TLS library is the openssl gem on CRuby and the `openssl` package on Spinel, both over the libssl of the system. The text of RFC 9113 sections 3.2 and 9.2 and of RFC 7301 section 3.2 was read on 2026-12-04.

## Rules of the RFCs as written

| Rule | Section | What Tana does |
|---|---|---|
| "HTTP/2 over TLS uses the "h2" protocol identifier." | RFC 9113 3.2 | `Tana::Server::TLS.context` calls `TLS.alpn(context)` to select `h2` from the ALPN offer of the client (CRuby and Spinel). |
| "In the event that the server supports no protocols that the client advertises, then the server SHALL respond with a fatal "no_application_protocol" alert." | RFC 7301 3.2 | An ALPN offer with no `h2` and no `http/1.1` ends the handshake: the callback raises, and the counter `tls.handshake_failed` gets 1. |
| "Once TLS negotiation is complete, both the client and the server MUST send a connection preface" | RFC 9113 3.2 | The Session is the same as for a cleartext connection and starts with the preface. |
| TLS 1.2: compression and renegotiation disabled, and the cipher suites of Appendix A not used | RFC 9113 9.2.1, 9.2.2 | Not applicable: the listener takes TLS 1.3 alone. |

## The same as a cleartext listener

A TLS listener serves a connection by its first bytes, as a cleartext listener does (`policy/http1.md`): HTTP/2, a WebSocket over HTTP/1.1 when the server has it enabled, and a 426 for another HTTP/1.x request. ALPN selects `http/1.1` for a client that offers it and no `h2`, so that such a client gets the 426 with its text in place of a failed handshake (`test_curl_with_http1_alone_gets_a_426`, `test_http1_request_over_tls_gets_a_426`, `test_websocket_upgrade_over_tls`).

## Narrower than the RFCs

- TLS 1.3 alone (`min_version` is `TLS1_3_VERSION`). RFC 9113 9.2 permits TLS 1.2 with the restrictions of 9.2.1 and 9.2.2; with TLS 1.3 alone, the checks for compression, renegotiation and the prohibited cipher suites are not needed. A TLS 1.2 client fails the handshake (`test_tls_1_2_is_refused`).

## Wider than the RFCs

- A client that sends no ALPN extension is served as HTTP/2 with prior knowledge. RFC 9113 3.2 says a client "uses TLS with the ALPN extension", and says nothing of a server that gets none. HAProxy with `proto h2` on a `ssl` server line sends no ALPN extension (`test_haproxy_backend_with_proto_h2_and_no_alpn`). Bytes that are not an HTTP/2 preface end the connection as on a cleartext listener.

## Choices

| Rule id or setting | Choice |
|---|---|
| `TLS-CERTIFICATE` | `Tana::Server::TLS.context(certificates, key)` raises for PEM text with no certificate or with a certificate that has no end line. The first certificate is the certificate of the server, and the certificates after it are sent as its chain. |
| The handshake | Each listener allows `max_handshakes` concurrent handshakes (default 256) and `max_handshakes_per_address` per TCP peer (default 32, zero disables the per-peer limit). Refusals count as `refused.handshake`. The deadline is `preface_timeout`. |
| One call into the TLS library at a time | The reading thread, the writer thread and app threads use one TLS connection. `Tana::Server::TLS::Socket` makes each read and write as a call that does not wait, with a mutex held, and waits on the TCP socket with the mutex free. On CRuby the GVL already serializes the calls; the mutex is for a Spinel build, where threads run in parallel. Not measured. |
| The end of a connection | TLS has no half-close, so after a GOAWAY for a connection error the server waits `linger_timeout` for the peer to close with its sending side still open, then closes. `close` sends the close_notify alert when the socket takes it. A TLS error while reading is the end of the connection. |
| `hop_scheme` | `Tana::Request#hop_scheme` is `https` for a request of a TLS listener, and so is `rack.url_scheme` of the Rack adapter. |
| Client certificates | Not requested. |
| Session resumption and 0-RTT | Whatever the TLS library does by default; nothing is set. |

## Spinel

`test/spinel/server_tls.rb` compiles the listener and verifies TLS 1.3 with ALPN `h2` negotiation, a client with no ALPN extension, and rejection of an unsupported ALPN offer, with output equal to CRuby (after `matz/spinel#14851` added ALPN to Spinel's `openssl` package).

- `Tana::Server::TLS.alpn` lives in `lib/tana/server/tls.rb` and is applied by `Tana::Server::TLS.context` on both CRuby and Spinel.
- With a TLS listener in the program, the socket of `Session` has two types and the slot is widened (`test/spinel/report.rb`).

## Unverified

- Browsers. No browser was run against the TLS listener; a browser needs the test CA in its trust store.
- nginx and Caddy with a TLS connection to Tana as the upstream.
- The behavior under a TLS 1.3 KeyUpdate from the peer, and a write that needs a read first.
- The cost of the handshake thread and of the mutex, on CRuby and on Spinel.
- RFC 9113 9.2 says the TLS implementation "MUST support the Server Name Indication (SNI)"; the listener has one certificate and does not look at the server name.

## PROXY protocol v2

With `proxy_protocol: true`, the TCP peer must match a network in `config.proxy` before the listener reads the header. A missing trust configuration rejects the connection. The header and TLS handshake share one deadline.

* `PROXY-V2` rejects malformed or truncated input. Invalid headers and untrusted peers increment `tls.proxy_v2_failed`.
* `PROXY-V2-TIMEOUT` ends a header read at the deadline.
