# HTTP/1.1 policy

`Tana::HTTP1::Request`, `Tana::HTTP1::Chunked`, and `Tana::HTTP1::UpgradeRequest` implement HTTP/1.1, HTTP/1.0, and WebSocket upgrade parsing across `Tana::Server::HTTP1`, `Tana::Server::Reactor`, and `Tana::Server::Upgrade`, following RFC 9110, RFC 9112, and RFC 6455.

## First-byte protocol detection

Both cleartext and TLS listeners wait for the client's first bytes before writing to the socket:

| First bytes | Connection behavior |
|---|---|
| `PRI ` (HTTP/2 preface, RFC 9113 3.4) | Served as HTTP/2 (closed immediately if `--h1` was passed alone). |
| Printable request line ending in ` HTTP/1.0` or ` HTTP/1.1` | Full HTTP/1.x when enabled (`--h1`, `--reactor`, or `Rackup::Handler::Tana`); WebSocket upgrades only (`426` otherwise) under `--h1-websocket`; or `426` (`upgrade: HTTP/2.0`, `refused.http1`, and one-time `HTTP1-REQUEST` error notification) when HTTP/1 is disabled. Closed if `--h2` or `--h2c` was passed alone on the reactor. |
| Any other bytes | Routed to HTTP/2 and rejected as an invalid preface (`GOAWAY` with `PROTOCOL_ERROR`, passing `h2spec` `http2/3.5` case 2). |

On TLS listeners, ALPN selects `h2` when offered and falls back to `http/1.1` by default before running the same first-byte check ([tls.md](tls.md)).

## Translation to the HTTP/2 representation

`Tana::HTTP1::Request` translates each request head into a `Tana::HTTP2::HPACK::Block` and validates it with `Tana::HTTP2::RequestFields.check(fields, health_path)` ([request_fields.md](request_fields.md)):

* **Standard requests** populate `:method`, `:scheme` (`http` or `https`), `:authority` (from `Host`), `:path`, and lowercase headers, with `Request#http_version` set to `"HTTP/1.1"` or `"HTTP/1.0"`.
* **WebSocket upgrades** (`GET` over HTTP/1.1 with `Upgrade: websocket`, `Connection: upgrade`, valid `Sec-WebSocket-Key`, and no body headers) translate to extended `CONNECT` with `:protocol websocket` (RFC 8441). Accepting the request with `200` writes `HTTP/1.1 101 Switching Protocols` with `sec-websocket-accept` and logs `status=101`. Streamed `200` responses stay normal HTTP responses unless `accept_websocket` is called.
* **Hop-by-hop stripping** removes `host`, `connection`, `keep-alive`, `proxy-connection`, `transfer-encoding`, `upgrade`, and (on upgrades) `sec-websocket-key`. `te` is kept only when equal to `trailers`, and custom names listed in `Connection` pass through.
* **Response framing** uses `content-length` for known lengths, `transfer-encoding: chunked` (with optional trailers) for HTTP/1.1 streams, and connection-close framing on HTTP/1.0. `HEAD`, `204`, `205`, and `304` omit bodies, `103 Early Hints` is skipped on HTTP/1.0, and health checks carrying a request body close the socket after replying.

## Rules of the RFCs as written

| Rule id | Section | Condition | Response |
|---|---|---|---|
| `HTTP1-HOST` | RFC 9112 3.2 | Missing `Host` on HTTP/1.1, empty `Host`, or duplicate `Host`. | 400 |
| `HTTP1-CL-TE` | RFC 9112 6.3 | Both `Content-Length` and `Transfer-Encoding` present. | 400 |
| `HTTP1-CONTENT-LENGTH` | RFC 9112 6.3, RFC 9110 8.6 | Duplicate, empty, non-digit, or `> 18`-digit `Content-Length`. | 400 |
| `HTTP1-TRANSFER-ENCODING` | RFC 9112 6.1, 6.3 | `Transfer-Encoding` on HTTP/1.0, duplicate header, or value other than `chunked`. | 400 |
| `HTTP1-EXPECT` | RFC 9110 10.1.1 | `Expect` other than `100-continue` (case-insensitive). | 417 |
| `HTTP1-FIELD-NAME` | RFC 9112 5.1–5.2 | Whitespace before `:`, folded line (`obs-fold`), non-token byte, empty name, or missing `:` in headers or trailers. | 400 |
| `HTTP1-LINE-END` | RFC 9112 2.2 | Bare CR without LF in headers or trailers. | 400 |
| `HTTP1-CHUNK-SIZE` | RFC 9112 7.1 | Empty, non-hex, signed, padded, or `> 15`-hex-digit chunk size; bare CR/LF; or chunk extensions. | 400 |
| `HTTP1-CHUNK-CRLF` | RFC 9112 7.1 | Chunk data not followed by CRLF. | 400 |
| `HTTP1-METHOD` | RFC 6455 4.2.1 | Non-`GET` WebSocket upgrade. | 426 (upgrade-only) / 400 (HTTP/1.1) |
| `HTTP1-VERSION` | RFC 9112 2.3, RFC 6455 4.2.1 | Version other than `HTTP/1.1` or `HTTP/1.0`, or HTTP/1.0 WebSocket upgrade. | 400 (426 in upgrade-only mode) |
| `HTTP1-UPGRADE` | RFC 6455 4.2.1 | Missing `Upgrade: websocket` or `Connection: upgrade` in upgrade-only mode. | 426 |
| `HTTP1-WEBSOCKET-KEY` | RFC 6455 4.2.1 | Missing, duplicate, or malformed `Sec-WebSocket-Key` (22 base64 chars + `==`). | 400 |
| `WEBSOCKET-VERSION` | RFC 6455 4.2.1–4.2.2 | `Sec-WebSocket-Version` is not `13`. | 426 (`sec-websocket-version: 13`) |

## Narrower than the RFCs

| Rule id | Condition | Rationale |
|---|---|---|
| `HTTP1-LINE-END` | Bare LF without CR. | Prevents line-splitting mismatches with proxies. |
| `HTTP1-REQUEST-LINE` | Extra spaces, tabs, leading blank lines, or methods `> 32` bytes. | Removes request-line ambiguity. |
| `HTTP1-TARGET` | Non-origin-form target (except `OPTIONS *`), `#`, or bytes `<= 0x20` or `>= 0x7f`. | Eliminates proxy-form ambiguity. |
| `HTTP1-TRANSFER-ENCODING` | Stacked transfer codings (`gzip, chunked`, `chunked, chunked`). | Prevents TE smuggling. |
| `HTTP1-CHUNK-SIZE` | Chunk extensions (`5;ext=1`) or `> 15` hex digits. | Prevents chunk-extension smuggling and 64-bit overflow. |
| `HTTP1-BODY` | `Content-Length` or `Transfer-Encoding` on a WebSocket upgrade. | Upgrades carry no HTTP request body. |
| `HTTP1-FIELD-VALUE` | Control bytes (except HTAB) or `0x7f` in headers or trailers. | Matches HTTP/2 validation. |
| `HTTP1-HEAD-LENGTH` | Request head exceeds `max_header_list_size` (min 16 KiB). | Bounds pre-dispatch buffer memory. |
| `HTTP1-FIELDS` | More than 100 request header lines. | Bounds per-request header work. |
| `HTTP1-TRAILER-LENGTH`, `HTTP1-TRAILER-FIELDS` | Chunked trailers exceed 16 KiB or 32 fields (validated via `RequestFields.check_trailers`). | Matches HTTP/2 trailer policy. |

`TIMEOUT-BODY` returns `408` when uploads fall below `min_body_rate` (or stall past `idle_timeout` when rate checks are disabled). Setting `max_body_size = 0` accepts empty bodies only.

## Differential and fuzz verification

* **`rack-proof` oracle (`test/integration/test_rack_proof_http1.rb`):** Over 10,000 inputs run against the Lean RFC 9112 oracle with zero disagreements on accepted heads, consumed byte counts, fields, decoded bodies, and keep-alive persistence. For `HTTP-REQUEST-TARGET-INVALID`, the oracle recommends rejecting targets outside RFC 3986 but permits raw path and query bytes on delivery. Tana preserves the raw bytes under `REQUEST-PATH-FORM`.
* **`llhttp` differential (`test/http1/test_llhttp_differential.rb`):** Agrees identically with `llhttp` 8.1 on every mutually accepted request. Divergences consist of Tana's stricter smuggling rules (`HTTP1-LINE-END`, `HTTP1-FIELD-NAME`, `HTTP1-REQUEST-LINE`, `HTTP1-HOST`, `HTTP1-TARGET`) and custom HTTP token methods rejected by `llhttp`'s fixed enum.
* **Mutation and server suites:** Covered by `test/http1/test_request.rb`, `test_chunked.rb`, `test_mutation.rb`, `test/test_fuzz.rb` (`bench/fuzz.rb`), and `test/server/test_server_http1*.rb` across both threaded and reactor modes.
