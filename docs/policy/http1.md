# HTTP/1.1 policy

This document covers the rules of `Tana::HTTP1::Request` (`lib/tana/http1/request.rb`), `Tana::HTTP1::Chunked` (`lib/tana/http1/chunked.rb`), `Tana::HTTP1::UpgradeRequest` (`lib/tana/http1/upgrade_request.rb`), full HTTP/1.1 serving (`Tana::Server::HTTP1` and `Tana::Server::Reactor`), WebSocket-only upgrades (`Tana::Server::Upgrade`), and how listeners dispatch HTTP/1.x connections. The rules are based on RFC 9110, RFC 9112 (sections 2.2, 3, 5, 6, 7.1, and 9), and RFC 6455 (section 4.2.1).

## Modes and first-byte protocol detection

Cleartext listeners (TCP and UNIX sockets) and TLS listeners handle protocol detection the same way. The server writes nothing until the client sends its first bytes, and those bytes determine the protocol:

| First bytes | Connection behavior |
|---|---|
| `PRI ` (start of the HTTP/2 preface, RFC 9113 3.4) | Served as HTTP/2. |
| A printable request line ending with ` HTTP/1.0` or ` HTTP/1.1` | With `Tana::Server::HTTP1.enable(server)`, `tana serve --h1`, `Rackup::Handler::Tana` (which defaults to `Http1: true`), or `Tana::Server::Reactor` (`--reactor`): full HTTP/1.1 and HTTP/1.0 support (keep-alive, `Content-Length`, chunked bodies, trailers, `100-continue`, `103 Early Hints`, and WebSocket upgrades). With `Tana::Server::Upgrade.enable(server)` or `--h1-websocket`: WebSocket upgrades only, returning 426 for other HTTP/1.x requests. With neither enabled: 426 for all HTTP/1.x requests. |
| Any other bytes | Handed to HTTP/2, which rejects them as an invalid preface (`GOAWAY` with `PROTOCOL_ERROR` and close, passing h2spec `http2/3.5` case 2). |

When `--h1` is enabled by itself, the server closes connections that send an HTTP/2 preface. Likewise, when `--h2` or `--h2c` is used alone, the reactor rejects HTTP/1.x requests.

By default on TLS listeners, ALPN selects `h2` when offered and falls back to `http/1.1`, and the connection is then dispatched by its first bytes (`docs/policy/tls.md`).

When full HTTP/1.1 is not enabled, the 426 response includes `upgrade: HTTP/2.0`, `connection: Upgrade, close`, and a two-line text body. It also increments `refused.http1` and reports `HTTP1-REQUEST` once per server to the error handler.

## What the application sees

`Tana::HTTP1::Request` translates each HTTP/1.1 or HTTP/1.0 request head into the same `Tana::HTTP2::HPACK::Block` structure used by HTTP/2, and then validates it with `Tana::HTTP2::RequestFields.check(fields, health_path)` (`docs/policy/request_fields.md`):

* Normal requests are populated with `:method`, `:scheme` (`http` or `https`), `:authority` from `Host` (when present), `:path` from the request target, and remaining headers with lowercase names. `Request#http_version` returns `"HTTP/1.1"` or `"HTTP/1.0"`.
* WebSocket upgrades (`GET` over HTTP/1.1 with `Upgrade: websocket`, `Connection` containing `upgrade`, a valid `Sec-WebSocket-Key`, and no body headers) are translated into an extended `CONNECT` with `:protocol websocket`, matching RFC 8441 over HTTP/2. When the application accepts with 200, Tana writes `HTTP/1.1 101 Switching Protocols` along with `upgrade: websocket`, `connection: Upgrade`, and `sec-websocket-accept`, and logs the request as `GET ... status=101`.
* Hop-by-hop headers are stripped during translation: `host`, `connection`, `keep-alive`, `proxy-connection`, `transfer-encoding`, `upgrade`, and (for WebSocket upgrades) `sec-websocket-key`. `te` is preserved only when its value matches `trailers` (normalized to `"trailers"`). Custom headers listed in `Connection` are passed through.
* For response framing, responses with a known length send `content-length`. Streaming responses use `transfer-encoding: chunked` (with optional trailers) on HTTP/1.1, while HTTP/1.0 omits chunking and closes the connection when done. `HEAD`, 204, 205, and 304 responses omit their bodies (including server-generated errors to `HEAD`). `103 Early Hints` is omitted on HTTP/1.0, and health probes carrying a non-zero body close the connection after responding.

## Rules of the RFCs as written

| Rule id | Section | Condition | Response |
|---|---|---|---|
| `HTTP1-HOST` | RFC 9112 3.2 | Missing `Host` on HTTP/1.1, empty `Host`, or duplicate `Host`. | 400 |
| `HTTP1-CL-TE` | RFC 9112 6.3 item 3 | Both `Content-Length` and `Transfer-Encoding` appear on the same request. | 400 |
| `HTTP1-CONTENT-LENGTH` | RFC 9112 6.3, RFC 9110 8.6 | Duplicate `Content-Length`, empty or non-digit `Content-Length`, or more than 18 digits. | 400 |
| `HTTP1-TRANSFER-ENCODING` | RFC 9112 6.1, 6.3 | `Transfer-Encoding` on HTTP/1.0, duplicate `Transfer-Encoding`, or any value other than `chunked`. | 400 |
| `HTTP1-EXPECT` | RFC 9110 10.1.1 | `Expect` value other than `100-continue` (case-insensitive). | 417 |
| `HTTP1-FIELD-NAME` | RFC 9112 5.1, 5.2 | Whitespace before `:`, folded header line (`obs-fold`), non-token byte, empty name, or missing `:` (in request head or chunked trailers). | 400 |
| `HTTP1-LINE-END` | RFC 9112 2.2 | Bare CR without LF (in request head or trailers). | 400 |
| `HTTP1-CHUNK-SIZE` | RFC 9112 7.1 | Empty, non-hex, signed, whitespace-padded, or overlong (`> 15` hex digits) chunk size; bare CR or LF on a size line; or chunk extensions. | 400 |
| `HTTP1-CHUNK-CRLF` | RFC 9112 7.1 | Chunk payload is not followed by an exact CRLF. | 400 |
| `HTTP1-METHOD` | RFC 6455 4.2.1 item 1 | Non-`GET` WebSocket upgrade request. | 426 (upgrade-only) / 400 (full HTTP/1.1) |
| `HTTP1-VERSION` | RFC 9112 2.3, RFC 6455 4.2.1 | Protocol version other than `HTTP/1.1` or `HTTP/1.0`, or a WebSocket upgrade over `HTTP/1.0`. | 400 (or 426 in upgrade-only mode) |
| `HTTP1-UPGRADE` | RFC 6455 4.2.1 items 3 and 4 | In upgrade-only mode (`Tana::HTTP1::UpgradeRequest`): missing `Upgrade: websocket` or `Connection: upgrade`. | 426 |
| `HTTP1-WEBSOCKET-KEY` | RFC 6455 4.2.1 item 5 | Missing, duplicate, or invalid `Sec-WebSocket-Key` (must be 22 base64 characters followed by `==`). | 400 |
| `WEBSOCKET-VERSION` | RFC 6455 4.2.1 item 6, 4.2.2 | `Sec-WebSocket-Version` is not `13`. | 426 with `upgrade: websocket` and `sec-websocket-version: 13` |

## Narrower than the RFCs

| Rule id | Condition | Why |
|---|---|---|
| `HTTP1-LINE-END` | Bare LF without CR (RFC 9112 2.2 permits tolerating bare LF). | Prevents line-boundary disagreement with upstream proxies. |
| `HTTP1-REQUEST-LINE` | Extra spaces, tabs, leading blank lines before the request line, or a method longer than 32 bytes. | Eliminates request-line parsing ambiguity. |
| `HTTP1-TARGET` | Targets other than origin-form (starting with `/`) or `*` for `OPTIONS`, a literal `#`, or bytes `<= 0x20` or `>= 0x7f`. | Covers direct and reverse-proxy origin traffic without proxy-form ambiguity. |
| `HTTP1-TRANSFER-ENCODING` | Only `Transfer-Encoding: chunked` is accepted; stacked codings (`gzip, chunked`, `chunked, chunked`) are rejected. | Prevents transfer-encoding smuggling. |
| `HTTP1-CHUNK-SIZE` | Chunk extensions (`5;ext=1`) are rejected and chunk sizes are capped at 15 hex digits. | Eliminates chunk-extension smuggling and 64-bit overflow. |
| `HTTP1-BODY` | `Content-Length` or `Transfer-Encoding` on a WebSocket upgrade request. | No request body precedes WebSocket framing. |
| `HTTP1-FIELD-VALUE` | Control bytes other than HTAB, or `0x7f`, in head or trailer values. | Matches HTTP/2 field-value validation. |
| `HTTP1-HEAD-LENGTH` | Request head exceeds `max_header_list_size` (minimum 16,384 bytes). | Bounds pre-dispatch connection memory. |
| `HTTP1-FIELDS` | More than 100 header lines in a request head. | Bounds per-request parsing work. |
| `HTTP1-TRAILER-LENGTH` | Chunked trailer section exceeds 16,384 bytes. | Bounds trailer memory. |
| `HTTP1-TRAILER-FIELDS` | More than 32 trailer fields in a chunked body; trailers also pass through `HTTP2::RequestFields.check_trailers` (rejecting pseudo-headers, connection-specific headers, and underscores). | Matches HTTP/2 trailer validation. |

## Reading requests

The head scanner tracks the previous buffer length and rechecks up to three bytes across read boundaries. The upgrade-only listener uses the same parser and requires an HTTP/1.1 `GET` WebSocket upgrade. A streamed 200 response remains an ordinary HTTP response until the application explicitly accepts the upgrade, at which point Tana writes 101.

`TIMEOUT-BODY` returns 408 when an upload falls below the minimum body rate. If rate checks are disabled, body reads time out after `idle_timeout` seconds without incoming data. Setting `max_body_size` to 0 permits empty bodies only. Invalid chunked trailers return 400 if the response head has not yet been sent.

## Compared with the rack-proof oracle

`test/integration/test_rack_proof_http1.rb` runs the `rack-proof` corpus (authored, grammar, and generated scenarios totaling over 10,000 unique inputs) against the Lean RFC 9112 oracle:

* `Tana::HTTP1::UpgradeRequest` plus `RequestFields.check` shows zero disagreements with the oracle on accepted heads, including inputs with injected WebSocket upgrade headers (after stripping hop-by-hop fields and normalizing `te: trailers`).
* `Tana::HTTP1::Request` plus `RequestFields.check` and `Tana::HTTP1::Chunked` (or fixed `Content-Length`) shows zero disagreements with the oracle on acceptance, consumed byte count, method, target, `Host`, regular fields, decoded body bytes, and connection persistence (`after: :close`), with zero incomplete inputs that the oracle requires rejecting.

One recorded deviation remains: targets containing characters outside RFC 3986 (such as `#fragment`, `{`, `\`, or invalid `%` escapes) are passed through where the oracle cites `RACK-PATH-INFO-FORM`, subject to `REQUEST-PATH-FORM` (`docs/policy/request_fields.md`).

## Fuzz and server coverage

* `test/http1/test_request.rb` and `test/http1/test_chunked.rb` cover exact boundary limits, smuggling rejections, chunked streaming, and trailer limits.
* `test/http1/test_mutation.rb` runs seeded byte mutations against HTTP/1 request heads and chunked streams, along with random chunk-split sequences.
* `test/test_fuzz.rb` runs seeded mutations across each target in `test/support/fuzz_targets.rb` (request head, chunked decoder, HPACK, frames, the HTTP/2 connection engine, and multipart) and replays any regression inputs saved in `test/fuzz/`. The targets verify that a reused head parser matches a fresh parser, and that the chunked decoder produces the same result regardless of how input bytes are split. `bench/fuzz.rb` runs coverage-guided fuzzing over the same targets.
* `test/http1/test_llhttp_differential.rb` differentially tests authored requests and seeded mutations against llhttp 8.1. Whenever both parsers accept a request, they agree on method, target, version, `Host`, regular headers, body bytes, and message boundary. Where they diverge, llhttp is generally more permissive (Tana rejects under `HTTP1-FIELD-NAME`, `HTTP1-REQUEST-LINE`, `HTTP1-HOST`, `HTTP1-LINE-END`, or `HTTP1-TARGET`), whereas cases Tana accepts and llhttp rejects are custom methods rejected by llhttp's fixed method list (`HPE_INVALID_METHOD`). Also, llhttp finishes a head at `CR LF LF` where Tana waits for `CR LF CR LF` and rejects the head once the next request arrives.
* `test/server/test_server_http1.rb`, `test/server/test_server_http1_reactor.rb`, and `test/server/test_server_boundaries.rb` verify the full HTTP/1 server matrix (keep-alive, pipelining, chunked requests and responses, trailers, `100-continue`, `103 Early Hints`, `HEAD`, 204, HTTP/1.0, WebSockets, Rack `SERVER_PROTOCOL`, and idle, write, and body-rate timeouts) against both the threaded server and the reactor.
