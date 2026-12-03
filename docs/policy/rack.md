# Rack adapter policy

This document covers the design choices of `Tana::Rack::Adapter`, the native Tana application that wraps a Rack 3 app (`require "tana/rack"`), compared against the Rack 3.2 `SPEC.rdoc`. The adapter is verified under `Rack::Lint` in `test/test_rack.rb` (using the in-memory transport) and `test/server/test_server_rack.rb` (behind `Tana::Server`).

Because the adapter uses a `Hash` for the Rack environment and requires `tempfile`, it is excluded from the Spinel build.

## The Rack environment

| Key | Value | Rack SPEC note |
|---|---|---|
| `REQUEST_METHOD` | `:method` | Required. |
| `SCRIPT_NAME` | `""` | May be empty when the app is mounted at the server root. |
| `PATH_INFO` | Part of `:path` before the first `?`, without percent-decoding | May remain percent-encoded when originating from a URL. |
| `QUERY_STRING` | Part of `:path` after the first `?`, or `""` | Always required. |
| `REQUEST_URI` | `:path` | Not in the SPEC, but read by Rails. |
| `SERVER_PROTOCOL` | `HTTP/2` (or `HTTP/1.1` / `HTTP/1.0` over HTTP/1) | Matches `HTTP\/\d(\.\d)?`. |
| `SERVER_NAME`, `SERVER_PORT`, `HTTP_HOST` | Derived from `:authority`, or from `host` when `:authority` is absent: `HTTP_HOST` is the full authority, `SERVER_NAME` is its host, and `SERVER_PORT` is its port (when present). If neither header exists, `SERVER_NAME` falls back to `server_name` (`localhost`) and `HTTP_HOST` is omitted. | `SERVER_PORT` is included when a port is present. |
| `CONTENT_TYPE`, `CONTENT_LENGTH` | From `content-type` and `content-length` (never `HTTP_CONTENT_TYPE` or `HTTP_CONTENT_LENGTH`) | The SPEC forbids `HTTP_CONTENT_TYPE` and `HTTP_CONTENT_LENGTH`. |
| `HTTP_*` | All other headers, with repeated fields joined by `Tana::Fields` (`HTTP_COOKIE` with `; `, others with `, `) | |
| `REMOTE_ADDR` | `Tana::Request#remote_address`, omitted when unresolved | Not in the SPEC. |
| `rack.url_scheme` | `Tana::Request#hop_scheme` (`http` on cleartext listeners, `https` on TLS listeners, or forwarded scheme when trusted) | Should reflect the last hop (or trusted proxy scheme). |
| `rack.protocol` | `[:protocol]` for extended `CONNECT` requests | Represents the HTTP/2+ `:protocol` pseudo-header. |
| `rack.input` | Input stream (see below) | |
| `tana.draining` | Zero-argument callable returning whether the server is draining or stopping | Check inside a streaming loop. |
| `tana.websocket` | `Tana::Rack::Acceptor`, present only for extended `CONNECT` requests with `:protocol` set to `websocket` | Server-specific keys must include a dot and a unique prefix. |
| `rack.errors` | Configured `errors` stream (default `$stderr`) | |
| `rack.early_hints` | Callable that sends a 103 response | |
| `rack.response_finished` | `Array` of callables run in reverse order after the response finishes and the body closes, receiving the error or `nil` | Called in reverse order. |

`rack.hijack` is a one-shot callable during the Rack app call on cleartext HTTP/1. Tana omits the callback for chunked requests and for fixed-length bodies held in a server spool file. The callback can restore unread in-memory input and socket read-ahead bytes. Direct TLS uses a wrapper around the encrypted socket, and HTTP/2 multiplexes requests. Neither exposes the callback. Tana leaves `rack.hijack?` absent because it does not implement partial hijack.

Full hijack transfers the socket to the application with unread fixed-length input and read-ahead bytes restored to the Ruby IO buffer. The application owns framing, timeouts and closure. Tana records an unknown status (0), closes the ignored Rack body and runs `rack.response_finished` when the app returns. A repeated or expired call raises `IOError`.

Headers containing `_` never reach the Rack environment (where `x_a` and `x-a` would both map to `HTTP_X_A`), because Tana rejects them earlier with 400 (`docs/policy/request_fields.md`).

## `rack.input` and `CONTENT_LENGTH`

HTTP/1 retains the buffered body until the request finishes or the application consumes the body. If HTTP/2 teardown discards unread bytes, the next read from the transport raises `Tana::Error` with rule `STREAM-CANCELLED`. Applications should discard partial input on a read error.

In streaming mode the body deadline includes application time while the upload is incomplete. HTTP/1 checks the deadline when reading from the socket. HTTP/2 tracks the deadline per stream.

* By default the server receives the complete body before dispatch. Bodies up to `body_buffer_limit` stay in memory. Larger bodies go to an unlinked temporary file. In both cases `rack.input` reads through the server body reader. The adapter sets `CONTENT_LENGTH` from the header or the decoded byte count. A request with no body and no length header omits `CONTENT_LENGTH`.
* In streaming mode (`stream_request_bodies = true` or `body_buffer_limit = 0`), the application can receive an incomplete body. With a declared length, `rack.input` reads arriving bytes directly. Without a known length, the adapter copies the body to a separate `Tempfile` on the application thread, sets `CONTENT_LENGTH` for nonempty input and removes the file after the response. The adapter charges this file to `max_spool_bytes` and `max_spool_bytes_per_address`.
* For extended `CONNECT` requests, `CONTENT_LENGTH` is omitted, no body is spooled, and `rack.input` is empty. Tunnel bytes are exchanged via the streaming body only after the application accepts the upgrade via `rack.protocol` or `tana.websocket`. This prevents an application that reads `rack.input` on an unaccepted upgrade request (such as `rack-proof`'s probe app behind HAProxy) from blocking indefinitely on an open tunnel.

`rack.input` implements `read`, `gets`, `each`, and `close` returning `BINARY` Strings. It does not implement `rewind`, which Rack 3 no longer requires.

## The response

* A status outside 200–599 is treated as an application error (500).
* Response headers starting with `rack.` are stripped. Hop-by-hop headers (`connection`, `keep-alive`, `proxy-connection`, `transfer-encoding`, and `upgrade`) are also stripped (RFC 9113 8.2.2).
* `Array` header values are emitted as one header field per element. Values containing CR or LF raise an error (500), since Rack 3 forbids newline-joined headers (such as Rack 2's `set-cookie` convention). Leading and trailing spaces and tabs are trimmed from response header values after rejecting CR and LF.
* If the application sets `content-length`, Tana verifies it against the actual bytes written (`RESPONSE-CONTENT-LENGTH`).
* Bodies responding to `to_ary` with a single `String` and no `content-length` header are sent in one write with `content-length` set automatically. Bodies responding to `to_path` are streamed from disk in 64 KB chunks (without `sendfile`). Other enumerable bodies are written chunk by chunk.
* Streaming bodies responding to `call` receive a stream supporting `read`, `write`, `<<`, `flush`, `close`, `close_read`, `close_write`, and `closed?`. The adapter flushes the response head before calling the body so bidirectional streams (such as echo servers) can immediately read request data from clients waiting for response headers.
* Returning a matching `rack.protocol` response header explicitly accepts an extended `CONNECT` upgrade: the protocol must appear in `env["rack.protocol"]`, status 101 is translated to 200 on HTTP/2, and the streaming body reads and writes raw tunnel bytes. In this mode, the application handles WebSocket framing itself and `Tana::WebSocket` is not used.
* Using `env["tana.websocket"]` accepts a WebSocket with Tana's own codec. `protocols` lists the client's offered subprotocols, and `accept(protocol, max_message_size, extension)` sends 200 and returns a `Tana::WebSocket::Connection`. The application returns a response whose body responds to `call`; the adapter ignores the status and headers of that response (including any `rack.protocol` header) and invokes the body with the connection on the request thread. `lib/tana/action_cable.rb` uses this path.
* On a WebSocket accepted through Rack, `close_read` and `close_write` each perform the same closing handshake as `close`. WebSockets have no half-close. Rack::Lint wraps the body argument and exposes only Rack stream methods. Keep the connection returned by `accept` to call WebSocket methods such as `write_binary` or `ping` under lint.
* If an application responds to an extended `CONNECT` request with a 2xx status but does not accept it via `rack.protocol` (or `tana.websocket`), Tana returns `:status 501` with an empty body. Because a 2xx to `CONNECT` establishes a tunnel (RFC 8441 section 5), and HAProxy converts arbitrary HTTP/1.1 `Upgrade` requests into extended `CONNECT`, apps ignoring upgrades would otherwise falsely accept them. The adapter closes the app's body and reports `RACK-CONNECT-UNACCEPTED` to `on_error`. Non-2xx statuses are forwarded as returned by the application.
* `close` is called once on the response body across all exit paths: normal completion, `HEAD` responses, cancelled streams, write timeouts, and exceptions.
* Exceptions raised before the response head is sent are logged to `rack.errors`, reported to `on_error`, and answered with 500. Exceptions raised after the response head is sent are logged to `rack.errors` and re-raised so the server resets the stream. In both cases, `rack.response_finished` callbacks receive the exception.

## Additional Rack choices

1. `rack.url_scheme` defaults to the listener scheme, and can be overridden by a trusted proxy with `--proxy-scheme` (and host with `--proxy-host`). Raw `Forwarded`, `X-Forwarded-*`, and `Client-IP` headers are omitted from the Rack environment.
2. `SERVER_PORT` is omitted whenever the authority contains no explicit port, including default ports 80 and 443.
3. `CONTENT_LENGTH` is omitted for requests with no body (0 bytes received).
4. The adapter itself writes the 500 response for pre-head exceptions so that `rack.response_finished` runs after the response is sent. `tana serve` wires `on_error` to the server's error hook.
5. `Tempfile` spooling relies on `Config#max_body_size` (`LIMIT-BODY`, 413) and `Config#max_rack_spool_bytes` (`docs/policy/deployment.md`) to bound disk usage.
6. `rack.input` is present on every request, with or without a body.
7. `Tana::Request#form`, `Tana::Server::Uploads`, and Tana's other field-value parsers are bypassed, since Rack applications do their own parsing.
8. `tana serve FILE.ru` loads the rackup file with `Rack::Builder` (requiring the `rack` gem only on this path), and `--lint` wraps the app in `Rack::Lint`. `Rackup::Handler::Tana` also provides a Rackup handler (`test/test_rackup_handler.rb`).

## Rails

`test/integration/test_rails.rb` serves a single-file Rails 8.1 app (`test/integration/rails/config.ru`, using `action_controller/railtie`) via `tana serve` and drives it with Tana's HTTP/2 test client (skipped if `rails` is not installed). The suite covers:

* Routing, query parameters, and `request.scheme`, `ssl?`, `host`, `port`, and `remote_ip` (run with `--trust-proxy unix --proxy-header x-forwarded-for --proxy-scheme`).
* URL-encoded forms with nested and array parameters, plus JSON request bodies.
* A 3.6 MB multipart upload both with `content-length` (streamed through `rack.input`) and without `content-length` (spooled to a `Tempfile` so Rails receives `CONTENT_LENGTH`).
* Session cookies and additional cookies: one `set-cookie` field per cookie, and a joined `cookie` header on subsequent requests.
* `ActionController::Live` streaming, `send_file`, redirects (`location` preserving the request authority), 204, `HEAD`, 500 on unhandled exceptions, and 404.

### Active Record and the thread pool

`test/integration/test_rails_active_record.rb` runs a generated Rails app with Active Record on SQLite, sizing the database connection pool to match Tana's worker slots, and verifies that no requests encounter `ActiveRecord::ConnectionTimeoutError`.

### Production

`test/integration/test_rails_production.rb` runs a generated Rails 8.1 app in production mode with `force_ssl` behind nginx. With `assume_ssl` enabled, Rails accepts requests without a forwarded scheme. With `assume_ssl` disabled, plain HTTP requests redirect to HTTPS and Tana trusts `X-Forwarded-Proto` from nginx. Both HTTPS paths return 200 with HSTS, a secure cookie, and an HTTPS URL.

The test also precompiles CSS with Propshaft and checks the asset path against the manifest. Rails serves the file with `Cache-Control: public, max-age=31556952` (from Rails's default `1.year.to_i` production setting). When Rails static file serving is disabled, Tana's `--public public` serves the same CSS without adding a `Cache-Control` header.

Action Cable integration is covered separately in `docs/policy/action_cable.md`.

## Unverified

* `Rack::Lint` validates the environment hash and application responses, while server-level lifecycle details (closing the body on every error path and the execution order of `rack.response_finished`) are verified only by Tana's own test suite.
