# HTTP/1.1 policy

The choices of `Tana::HTTP1::Request` (`lib/tana/http1/request.rb`), `Tana::HTTP1::Chunked` (`lib/tana/http1/chunked.rb`), `Tana::HTTP1::UpgradeRequest` (`lib/tana/http1/upgrade_request.rb`), full HTTP/1.1 serving (`Tana::Server::HTTP1` and `Tana::Server::Reactor`), WebSocket-only upgrades (`Tana::Server::Upgrade`), and what a listener does with an HTTP/1.x connection. Based on RFC 9110, RFC 9112 (sections 2.2, 3, 5, 6, 7.1, 9), and RFC 6455 (section 4.2.1).

## Modes and first-byte protocol detection

A cleartext listener (TCP or UNIX socket) and a TLS listener behave the same way. The server writes nothing until the client sends its first bytes, and the first bytes select the protocol:

| First bytes | What the connection gets |
|---|---|
| `PRI ` (start of the HTTP/2 preface, RFC 9113 3.4) | HTTP/2 |
| A first line of printable bytes ending with ` HTTP/1.0` or ` HTTP/1.1` | With `Tana::Server::HTTP1.enable(server)`, `tana serve --http1`, `Rackup::Handler::Tana` (default `Http1: true`), or `Tana::Server::Reactor` (`--reactor`): full HTTP/1.1 / HTTP/1.0 keep-alive, Content-Length, chunked bodies, trailers, 100-continue, 103 Early Hints, and WebSocket upgrades. With `Tana::Server::Upgrade.enable(server)` or `--http1-websocket`: WebSocket upgrades only, 426 for other HTTP/1.x requests. With neither: 426 for every HTTP/1.x request. |
| Other bytes | HTTP/2, which refuses them as an invalid preface: GOAWAY with `PROTOCOL_ERROR` and close (h2spec `http2/3.5` case 2 passes) |

On TLS listeners ALPN selects `h2` when offered and falls back to `http/1.1`; the connection is then served by its first bytes (`policy/tls.md`).

The 426 response (when full HTTP/1.1 is not enabled) carries `upgrade: HTTP/2.0`, `connection: Upgrade, close`, and a two-line text body, increments `refused.http1`, and reports `HTTP1-REQUEST` once per server to the error handler.

## What the app sees

`Tana::HTTP1::Request` converts each HTTP/1.1 or HTTP/1.0 head into the same `Tana::HTTP2::HPACK::Block` representation used by HTTP/2, then runs `Tana::HTTP2::RequestFields.check(fields, health_path)` (`policy/request_fields.md`):

- Normal requests: `:method`, `:scheme` (`http` or `https`), `:authority` from `Host` (when present), `:path` from the request target, and remaining fields with lowercase names. `Request#http_version` is `"HTTP/1.1"` or `"HTTP/1.0"`.
- WebSocket upgrades (`GET` over HTTP/1.1 with `Upgrade: websocket`, `Connection: ... upgrade ...`, valid `Sec-WebSocket-Key`, and no body headers): converted to an extended `CONNECT` with `:protocol websocket`, matching RFC 8441 over HTTP/2. A 200 acceptance writes `HTTP/1.1 101 Switching Protocols` with `upgrade: websocket`, `connection: Upgrade`, and `sec-websocket-accept`, and logs as `GET ... status=101`.
- Hop-by-hop fields stripped from the converted block: `host`, `connection`, `keep-alive`, `proxy-connection`, `transfer-encoding`, `upgrade`, and (for WebSocket upgrades) `sec-websocket-key`. `te` is preserved only when its value matches `trailers` (stored canonically as `"trailers"`). Custom headers nominated in `Connection` are passed through.
- Response framing: responses with a known length send `content-length`; streaming responses over HTTP/1.1 use `transfer-encoding: chunked` (with optional trailers); streaming responses over HTTP/1.0 omit chunking and close the connection; `HEAD`, `204`, `205`, and `304` suppress bodies (including on server-generated error responses to `HEAD`); `103 Early Hints` is omitted on HTTP/1.0; health probes carrying a non-zero body close the connection instead of reusing it.

## Rules of the RFCs as written

| Rule id | Section | Condition | Response |
|---|---|---|---|
| `HTTP1-HOST` | RFC 9112 3.2 | Missing `Host` on HTTP/1.1, empty `Host`, or duplicate `Host`. | 400 |
| `HTTP1-CL-TE` | RFC 9112 6.3 item 3 | Both `Content-Length` and `Transfer-Encoding` in the same request. | 400 |
| `HTTP1-CONTENT-LENGTH` | RFC 9112 6.3, RFC 9110 8.6 | Duplicate `Content-Length`, non-digit or empty `Content-Length`, or more than 18 digits. | 400 |
| `HTTP1-TRANSFER-ENCODING` | RFC 9112 6.1, 6.3 | `Transfer-Encoding` in HTTP/1.0, duplicate `Transfer-Encoding`, or any value other than `chunked`. | 400 |
| `HTTP1-EXPECT` | RFC 9110 10.1.1 | `Expect` value other than `100-continue` (case-insensitive). | 417 |
| `HTTP1-FIELD-NAME` | RFC 9112 5.1, 5.2 | Whitespace before colon, folded line (`obs-fold`), non-token byte, empty name, or missing colon (head or chunked trailers). | 400 |
| `HTTP1-LINE-END` | RFC 9112 2.2 | Bare CR without LF (head or trailers). | 400 |
| `HTTP1-CHUNK-SIZE` | RFC 9112 7.1 | Empty, non-hex, signed, whitespace-padded, or overlong (`> 15` hex digits) chunk size, bare CR/LF on size line, or chunk extensions. | 400 |
| `HTTP1-CHUNK-CRLF` | RFC 9112 7.1 | Chunk data not followed by exact CRLF. | 400 |
| `HTTP1-METHOD` | RFC 6455 4.2.1 item 1 | Non-`GET` WebSocket upgrade request. | 426 (upgrade-only) / 400 (full HTTP/1.1) |
| `HTTP1-VERSION` | RFC 9112 2.3, RFC 6455 4.2.1 | Version other than `HTTP/1.1` or `HTTP/1.0`, or WebSocket upgrade over `HTTP/1.0`. | 400 (or 426 in upgrade-only mode) |
| `HTTP1-UPGRADE` | RFC 6455 4.2.1 items 3 and 4 | Upgrade-only mode (`Tana::HTTP1::UpgradeRequest`): missing `Upgrade: websocket` or `Connection: upgrade`. | 426 |
| `HTTP1-WEBSOCKET-KEY` | RFC 6455 4.2.1 item 5 | Missing, duplicate, or invalid `Sec-WebSocket-Key` (must be 22 base64 characters followed by `==`). | 400 |
| `WEBSOCKET-VERSION` | RFC 6455 4.2.1 item 6, 4.2.2 | `Sec-WebSocket-Version` is not `13`. | 426 with `upgrade: websocket` and `sec-websocket-version: 13` |

## Narrower than the RFCs

| Rule id | Condition | Why |
|---|---|---|
| `HTTP1-LINE-END` | Bare LF without CR (RFC 9112 2.2 allows tolerating bare LF). | Prevents line-boundary disagreement with upstream proxies. |
| `HTTP1-REQUEST-LINE` | Extra spaces, tabs, leading empty lines before the request line, or method longer than 32 bytes. | Eliminates request-line parsing ambiguity. |
| `HTTP1-TARGET` | Target other than origin-form (starting with `/`) or `*` for `OPTIONS`, or bytes `<= 0x20` or `>= 0x7f`. | Origin-form (plus `OPTIONS *`) covers reverse-proxy and direct origin traffic without proxy-form ambiguity. |
| `HTTP1-TRANSFER-ENCODING` | Only `Transfer-Encoding: chunked` is accepted; stacked codings (`gzip, chunked`, `chunked, chunked`) are rejected. | Prevents transfer-encoding smuggling. |
| `HTTP1-CHUNK-SIZE` | Chunk extensions (`5;ext=1`) are rejected and chunk size is capped at 15 hex digits. | Eliminates chunk-extension smuggling vectors and 64-bit overflow. |
| `HTTP1-BODY` | `Content-Length` or `Transfer-Encoding` on a WebSocket upgrade request. | No body precedes WebSocket framing. |
| `HTTP1-FIELD-VALUE` | Control bytes other than HTAB, or `0x7f`, in head or trailer field values. | Matches HTTP/2 field value validation. |
| `HTTP1-HEAD-LENGTH` | Request head above `max_header_list_size` (minimum 16,384 bytes). | Bounds pre-dispatch connection memory. |
| `HTTP1-FIELDS` | More than 100 header lines in a request head. | Bounds per-request parsing work. |
| `HTTP1-TRAILER-LENGTH` | Chunked trailer section above 16,384 bytes. | Bounds trailer memory. |
| `HTTP1-TRAILER-FIELDS` | More than 32 trailer fields in a chunked body; trailers also pass `HTTP2::RequestFields.check_trailers` (rejecting pseudo-headers, connection-specific headers, and underscores). | Matches HTTP/2 trailer validation. |

## Reading requests

The head scanner keeps the previous buffer length and rechecks up to three bytes at the boundary. The upgrade-only listener uses the same parser and requires an HTTP/1.1 GET with a WebSocket upgrade. A streamed 200 remains an ordinary response until the app explicitly accepts the upgrade. Acceptance sends 101.

`TIMEOUT-BODY` produces 408 when an upload falls below the minimum rate. With rate checks disabled, a body read times out after `idle_timeout` seconds without data. A zero `max_body_size` permits only an empty body. Invalid chunked trailers produce 400 while a response can still be sent.

## Compared with the rack-proof oracle

`test/integration/test_rack_proof_http1.rb` runs the authored, grammar, and generated scenarios of `rack-proof` (seed `20261203`, 10,000 generated, 10,826 unique inputs) against the Lean RFC 9112 oracle:

- `Tana::HTTP1::UpgradeRequest` + `RequestFields.check`: 0 disagreements with the oracle on accepted heads, including inputs with injected WebSocket upgrade headers. The comparison strips hop-by-hop fields and retains `te: trailers` in canonical form.
- `Tana::HTTP1::Request` + `RequestFields.check` + `Tana::HTTP1::Chunked` / fixed `Content-Length`: on 2026-12-16, 7,282 complete requests accepted, 2,937 rejected, 262 incomplete (0 incomplete inputs required to be rejected by the oracle), and 0 disagreements on acceptance, consumed bytes, method, target, `Host`, regular fields, decoded body bytes, or connection persistence (`after: :close`).

One recorded deviation remains: targets outside RFC 3986 (`#fragment`, `{`, `\`, or invalid `%` escapes) are passed through as received (`REQUEST-PATH-FORM` in `policy/request_fields.md`), where the oracle cites `RACK-PATH-INFO-FORM`.

## Fuzz and server coverage

- `test/http1/test_request.rb` and `test/http1/test_chunked.rb` cover exact boundary limits, smuggling rejections, chunked streaming, and trailer limits.
- `test/http1/test_mutation.rb` runs 4,000 seeded byte mutations on HTTP/1 request heads, 4,000 seeded byte mutations on chunked streams, and 200 random chunk-split sequences (92,774 assertions).
- `test/server/test_server_http1.rb`, `test/server/test_server_http1_reactor.rb`, and `test/server/test_server_boundaries.rb` verify the shared HTTP/1 server matrix (keep-alive, pipelining, chunked requests/responses, trailers, 100-continue, 103 Early Hints, `HEAD`, `204`, HTTP/1.0, WebSockets, Rack `SERVER_PROTOCOL`, idle/write/body-rate timeouts) against both threaded `Tana::Server` and `Tana::Server::Reactor`.
