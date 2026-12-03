# TLS policy

`Tana::Server::TLS` (`lib/tana/server/tls.rb`, `tls/listener.rb`, and `tls/socket.rb`) implements TLS 1.3 listeners against RFC 9113 (3.2 and 9.2) and RFC 7301 (3.2), backed by system `libssl` through CRuby's `openssl` gem or Spinel's `openssl` package.

## Protocol and ALPN rules

* **TLS 1.3 only (narrower than RFC 9113 9.2):** Tana sets `min_version = TLS1_3_VERSION` (`test_tls_1_2_is_refused`), eliminating TLS 1.2 compression, renegotiation, and cipher-suite blocklist checks.
* **ALPN negotiation (RFC 9113 3.2, RFC 7301 3.2):** With explicit protocol flags, ALPN selects only enabled protocols and aborts non-overlapping offers with `no_application_protocol` (`tls.handshake_failed`). With default settings, ALPN prefers `h2` and falls back to `http/1.1` so HTTP/1-only TLS clients receive a readable `426` response after the handshake. First bytes conflicting with the negotiated ALPN protocol close the connection.
* **Missing ALPN (wider than RFC 9113 3.2):** Clients omitting the ALPN extension (such as HAProxy `ssl` backends with `proto h2`, `test_haproxy_backend_with_proto_h2_and_no_alpn`) fall back to the same first-byte protocol detection used on cleartext listeners ([http1.md](http1.md)).

## Implementation choices

| Rule id / Area | Behavior |
|---|---|
| `TLS-CERTIFICATE` | `TLS.context(certificates, key)` raises if the PEM input lacks a complete certificate; the first certificate is the leaf and remaining certificates form the chain. |
| Handshake caps | Capped at `max_handshakes` per listener (default 256) and `max_handshakes_per_address` per IPv4 or IPv6 `/64` (default 32), sharing `preface_timeout` and recording refusals in `refused.handshake`. |
| Socket locking | `TLS::Socket` serializes non-blocking `libssl` reads and writes under a mutex (needed for parallel threads under Spinel) and releases the mutex while waiting on socket readiness, handling `:wait_readable` during TLS 1.3 `KeyUpdate` exchanges (`test_tls13_peer_key_update`). |
| Shutdown | Because TLS has no TCP half-close, error `GOAWAY` shutdowns keep the TLS session open for `linger_timeout` waiting for peer closure before sending `close_notify`. |
| Scheme and client auth | `hop_scheme` (and `rack.url_scheme`) defaults to `https`. Client certificates are disabled unless `--tls-client-ca` or `--tls-client-cert` is configured. |
| Tickets and 0-RTT | SNI contexts disable session resumption to isolate hosts, and early data (`max_early_data = 0`) is always disabled so requests never dispatch before handshake completion (`test_tls13_ticket_disallows_early_data`). |
| `PROXY-V2`, `PROXY-V2-TIMEOUT` | With `proxy_protocol: true`, the TCP peer must match `config.proxy` before reading the PROXY v2 header under `preface_timeout`; untrusted peers or malformed headers increment `tls.proxy_v2_failed`. |

## Verification

* **Upstreams (`test/integration/test_tls.rb`):** Verifies nginx and Caddy against a dual-protocol TLS 1.3 listener (CA verification, HTTP/1.1 and HTTP/2 forwarding, 300 KB transfers, and `502` on CA mismatch).
* **Spinel (`test/spinel/server_tls.rb`):** Compiles under Spinel and verifies ALPN `h2`, no-ALPN fallback, and invalid-ALPN rejection (widening the `Session` socket slot to two types in `test/spinel/report.rb`).

## Unverified

* Direct browser-to-Tana TLS without a custom local trust store, Spinel TLS mutex overhead under load, and SNI inspection on single-certificate listeners remain unverified (`test/browsers/test_browsers.rb` covers loopback TLS via WebDriver).
