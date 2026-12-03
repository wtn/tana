# Rack adapter policy

`Tana::Rack::Adapter` (`require "tana/rack"`) adapts Rack 3 applications to Tana against the Rack 3.2 `SPEC.rdoc`, verified under `Rack::Lint` in `test/test_rack.rb` and `test/server/test_server_rack.rb`. Because it relies on CRuby `Hash` environments and `tempfile`, it is excluded from Spinel builds.

## The Rack environment

| Key | Value | Notes |
|---|---|---|
| `REQUEST_METHOD`, `SCRIPT_NAME` | `:method` and `""` | Both required by Rack 3. |
| `PATH_INFO`, `QUERY_STRING`, `REQUEST_URI` | `:path` before `?` (undecoded), `:path` after `?` (or `""`), and full `:path` | `REQUEST_URI` is provided for Rails. |
| `SERVER_PROTOCOL` | `HTTP/2`, `HTTP/1.1`, or `HTTP/1.0` | Matches wire protocol. |
| `SERVER_NAME`, `SERVER_PORT`, `HTTP_HOST` | Uses the trusted forwarded host, `:authority` or `host` (fallback `SERVER_NAME` `localhost` with `HTTP_HOST` omitted) | An explicit port takes precedence. Otherwise `SERVER_PORT` uses the local TCP port, including on TLS connections, and is omitted on Unix sockets. |
| `CONTENT_TYPE`, `CONTENT_LENGTH` | From `content-type` and `content-length` (omitted when absent or 0-byte body) | `HTTP_CONTENT_TYPE` and `HTTP_CONTENT_LENGTH` are never set. |
| `HTTP_*` | Remaining headers (`HTTP_COOKIE` joined with `; `, others with `, `) | Underscore header names are rejected earlier (`REQUEST-FIELD-UNDERSCORE`), and raw `Forwarded`, `X-Forwarded-*`, and `Client-IP` headers are stripped. |
| `REMOTE_ADDR`, `rack.url_scheme` | `Request#remote_address` (if resolved) and `Request#hop_scheme` (`http` or `https`, honoring trusted `--proxy-scheme`) | |
| `rack.protocol`, `tana.websocket` | `:protocol` and `Tana::Rack::Acceptor` (when `:protocol` is `websocket`) | Extended `CONNECT` upgrades. |
| `rack.input`, `rack.errors` | Binary input reader (present on every request) and error stream (default `$stderr`) | |
| `rack.early_hints`, `tana.draining` | `103` sender callable and zero-arg drain-status callable | |
| `rack.response_finished` | `Array` of callbacks invoked in reverse order after body closure | Callbacks receive the first response error, including a `body.close` exception, or `nil` on success. |

`rack.hijack` is provided as a one-shot callable only on cleartext HTTP/1 requests whose bodies are neither chunked nor disk-spooled (`rack.hijack?` is omitted because partial hijack is unsupported). Calling it restores unread in-memory body and socket read-ahead bytes to the Ruby IO socket, transfers socket ownership to the application, records status `0`, closes the ignored Rack body, and runs `rack.response_finished`. Repeated or post-return calls raise `IOError`.

## `rack.input` and request bodies

`rack.input` implements `read`, `gets`, `each`, and `close` returning `BINARY` strings (without `rewind`, which Rack 3 dropped). If an HTTP/2 stream resets before the body is read, `read` raises `Tana::Error` (`STREAM-CANCELLED`).

* **Default buffered mode:** Tana enforces `Config#max_body_size` (`LIMIT-BODY`, returning `413`) and receives the complete body before dispatch (in memory up to `body_buffer_limit`, or in an unlinked server spool file above it), setting `CONTENT_LENGTH` from the header or decoded size.
* **Streaming mode (`stream_request_bodies = true` or `body_buffer_limit = 0`):** Known-length bodies stream directly as bytes arrive (bounded by `body_timeout`). Unknown-length bodies spool to an adapter `Tempfile` under `max_spool_bytes` and `max_spool_bytes_per_address` (`limit.rack_spool`) so `CONTENT_LENGTH` can be populated for non-empty uploads.
* **Extended `CONNECT`:** `CONTENT_LENGTH` is omitted and `rack.input` is empty until the upgrade is accepted via `rack.protocol` or `tana.websocket`, preventing unaccepted upgrade probes from hanging on open tunnels.

## Response handling

* Statuses outside `200..599` become `500`. Headers starting with `rack.` and hop-by-hop headers (`connection`, `keep-alive`, `proxy-connection`, `transfer-encoding`, `upgrade`) are stripped. `Array` header values emit separate fields, outer SP/HTAB is trimmed, CR/LF in values raises `500`, and explicit `content-length` values must match written bytes (`RESPONSE-CONTENT-LENGTH`).
* Single-string `to_ary` bodies send in one write with `content-length` inferred. `to_path` bodies stream in 64 KiB chunks, other enumerables stream chunk by chunk, and callable streaming bodies flush the head first and yield a bidirectional stream (`read`, `write`, `<<`, `flush`, `close`, `close_read`, `close_write`, `closed?`).
* **Extended `CONNECT` and WebSockets:** Returning a matching `rack.protocol` header accepts a raw tunnel (`101` becomes `200` on HTTP/2). Tana removes the app's `Sec-WebSocket-Accept` field and computes the value for HTTP/1.1 upgrades only. Calling `env["tana.websocket"].accept` uses `Tana::WebSocket::Connection` instead, ignoring the returned Rack status and headers (`close_read` and `close_write` run the full WebSocket close handshake). Returning `2xx` on an extended `CONNECT` without accepting either path is converted to `501` (`RACK-CONNECT-UNACCEPTED`) so apps that ignore `Upgrade` headers cannot accidentally open tunnels behind HAProxy.
* `body.close` runs once across all exit paths. Exceptions before the head return `500` via the adapter (so `rack.response_finished` runs afterward), while post-head exceptions log to `rack.errors` and reset the stream. Rack applications perform their own query/form parsing, bypassing `Tana::Request#form`.
* `tana serve FILE.ru` and `tana tune FILE.ru` evaluate `.ru` files with `Tana::Rack::Builder` and `Tana::Rack::URLMap` (`lib/tana/rack/builder.rb`) without loading the `rack` gem. If `rack` is installed in the bundle, `::Rack` is registered for lazy autoloading so `config.ru` files referencing `Rack::*` middleware continue to work, while `--lint` loads `rack/lint`. `Rackup::Handler::Tana` also provides a handler for `rackup` and `rails server`.

## Rails

* **Integration (`test/integration/test_rails.rb`):** Verifies Rails 8.1 routing, proxy headers, forms, JSON, 3.6 MB multipart uploads (with and without `content-length`), cookies, `ActionController::Live`, `send_file`, redirects, `204`, `HEAD`, `404`, and `500`.
* **Active Record (`test/integration/test_rails_active_record.rb`):** Verifies connection pool sizing without `ActiveRecord::ConnectionTimeoutError`.

### Production

`test/integration/test_rails_production.rb` tests a production Rails 8.1 app with `force_ssl` and Propshaft behind nginx: `assume_ssl` works without forwarded schemes, `X-Forwarded-Proto` avoids redirect loops when `assume_ssl` is off, and `--public public` serves precompiled assets cleanly when Rails static serving is disabled (see [action_cable.md](action_cable.md) for Action Cable).

## Unverified

* Error-path body closure and `rack.response_finished` ordering beyond `Rack::Lint` rely on Tana's test suite.
