# Rack adapter policy

The choices of `Tana::Rack::Adapter`, the native app that wraps a Rack 3 app (`require "tana/rack"`). The text of the Rack specification was compared on 2026-12-03 in `SPEC.rdoc` of rack 3.2.9. The adapter runs under `Rack::Lint` in `test/test_rack.rb` (over the transport in memory) and `test/server/test_server_rack.rb` (behind a `Tana::Server`).

The adapter is outside the Spinel build: it uses a Hash for the env and requires `tempfile`.

## The env

| Key | Value | Rack SPEC |
|---|---|---|
| `REQUEST_METHOD` | `:method` | required |
| `SCRIPT_NAME` | `""` | "may be an empty string, if the application corresponds to the root of the server" |
| `PATH_INFO` | the part of `:path` before the first `?`, with no percent-decoding | "may be percent-encoded when originating from a URL" |
| `QUERY_STRING` | the part of `:path` after the first `?`, or `""` | "always required" |
| `REQUEST_URI` | `:path` | not in the SPEC; Rails reads it |
| `SERVER_PROTOCOL` | `HTTP/2` | matches `HTTP\/\d(\.\d)?` |
| `SERVER_NAME`, `SERVER_PORT`, `HTTP_HOST` | from `:authority`, or from `host` for a request with no `:authority`: `HTTP_HOST` is the authority, `SERVER_NAME` its host, and `SERVER_PORT` its port when the authority has one. With neither field, `SERVER_NAME` is the `server_name` option (`localhost`) and there is no `HTTP_HOST`. | `SERVER_PORT`: "if the server is running on a non-standard port" |
| `CONTENT_TYPE`, `CONTENT_LENGTH` | the `content-type` and `content-length` fields; no `HTTP_CONTENT_TYPE` and no `HTTP_CONTENT_LENGTH` | "the environment must not contain the keys" |
| `HTTP_*` | each other field, with the values of a repeated field joined as `Tana::Fields` joins them: `HTTP_COOKIE` with `; `, the others with `, ` | |
| `REMOTE_ADDR` | `Tana::Request#remote_address`, absent when the server resolved none | not in the SPEC |
| `rack.url_scheme` | `Tana::Request#hop_scheme`: `http` for a cleartext listener | "should be set according to the last hop" |
| `rack.protocol` | `[:protocol]` for an extended CONNECT request | "the `:protocol` pseudo-header (HTTP/2+)" |
| `rack.input` | see below | |
| `tana.websocket` | a `Tana::Rack::Acceptor`, present only for an extended CONNECT request with `:protocol` `websocket` | "The server and application can store their own data in the environment, too. The keys must contain at least one dot, and should be prefixed uniquely." |
| `rack.errors` | the `errors` option (`$stderr`) | |
| `rack.early_hints` | a callable that sends a 103 response | |
| `rack.response_finished` | an Array; the callables run after the response and the close of the body, the last first, with the error or nil | "called in reverse order" |

There is no `rack.hijack` and no `rack.hijack?`: the SPEC makes both optional.

A request field name with `_` does not reach the env, where `x_a` and `x-a` would both be `HTTP_X_A`: the engine answers such a request with a 400 (`policy/request_fields.md`).

## rack.input and CONTENT_LENGTH

- A body that the server holds whole (it ended within `Config#body_buffer_limit`): `rack.input` reads it, and `CONTENT_LENGTH` is the `content-length` field, or the count of bytes received for a body with no `content-length` field. A request with no body has no `CONTENT_LENGTH`.
- A larger body with a `content-length` field: `rack.input` reads the stream as it arrives, and each read returns flow-control window to the client.
- A larger body with no `content-length` field (a streamed upload through HAProxy): the adapter reads the body to a Tempfile on the app thread, then sets `CONTENT_LENGTH` and gives the file as `rack.input`. Rails reads `CONTENT_LENGTH` bytes from the body, so a body with no length would read as empty. The server answers 413 for a body above `Config#max_body_size` while the body arrives, and the app is then not called. The file is removed after the response.
- An extended CONNECT request has no `CONTENT_LENGTH` and is not read to a file, and its `rack.input` is empty: the bytes of the tunnel are read through the stream of the streaming body after the app accepted with `rack.protocol`. An app that reads `rack.input` of an upgrade request it does not accept would otherwise wait for the end of a tunnel (the probe app of rack-proof does, behind HAProxy).

`rack.input` has `read`, `gets`, `each` and `close`, with BINARY Strings. It has no `rewind`; the SPEC of Rack 3 requires none.

## The response

- A status below 200 or above 599 is an error of the app (500).
- A header whose name starts with `rack.` is not sent. `connection`, `keep-alive`, `proxy-connection`, `transfer-encoding` and `upgrade` are dropped (RFC 9113 8.2.2).
- An Array value is sent as one field per element. A value with a newline is an error (500): Rack 2 apps joined `set-cookie` values that way and Rack 3 forbids it.
- A `content-length` header of the app is checked against the bytes written (`RESPONSE-CONTENT-LENGTH`).
- A body with `to_ary` of one String and no `content-length` header is sent with `content-length` and in one write. A body with `to_path` is read from the file in 64 KB pieces; there is no sendfile. Another enumerable body is written piece by piece. A body with `call` gets a stream with `read`, `write`, `<<`, `flush`, `close`, `close_read`, `close_write` and `closed?`. The adapter sends the response head before the call, so a body that reads the request first (an echo over a bidirectional stream) gets the request bytes from a client that waits for the head.
- `rack.protocol` in the response headers accepts an extended CONNECT request: the value has to be in `rack.protocol` of the env, a status of 101 becomes 200, and the streaming body reads and writes the bytes of the tunnel. The app does the WebSocket framing; `Tana::WebSocket` is not used by the adapter.
- `env["tana.websocket"]` accepts a WebSocket with the codec of Tana: `protocols` is the offer of the client, and `accept(protocol, max_message_size, extension)` sends the 200 and returns the `Tana::WebSocket::Connection`. The app then returns a response whose body responds to `call`; the adapter does not send the status and the headers of that response, and calls the body with the connection on the thread of the request. An app that calls `accept` must not also answer through `rack.protocol`: after `accept` the `rack.protocol` header is ignored with the other headers. `lib/tana/action_cable.rb` accepts this way.
- An extended CONNECT request that the app answers with a 2xx and no `rack.protocol` header gets `:status 501` with no body: a 2xx to CONNECT is an accepted tunnel (RFC 8441 section 5), and the app accepted none. HAProxy turns an HTTP/1.1 request with `Connection: Upgrade` and an `Upgrade` value of its choice into an extended CONNECT, so an app that ignores the upgrade and answers 200 is the common case. The adapter closes the body of the app and gives a `Tana::Error` with the rule `RACK-CONNECT-UNACCEPTED` to `on_error`. A status outside 2xx goes out as the app wrote it.
- `close` is called on the body once, after the completion, a HEAD response, a cancelled request, a write timeout and an exception.
- An exception before the response head: the adapter writes the error to `rack.errors` and answers 500. An exception after the response head: the adapter writes the error to `rack.errors` and raises, and the server resets the stream. `rack.response_finished` callables get the error in both cases.

## Additional Rack choices

1. `rack.url_scheme` is the scheme of the listener (`Tana::Request#hop_scheme`, `http` for a cleartext listener) and not `:scheme`: HAProxy sends `:scheme: https` for an HTTP/1.1 client on a cleartext hop (`test/captures/NOTES.md`). Rails learns the scheme of the client from `X-Forwarded-Proto`.
2. `SERVER_PORT` is absent when the authority has no port, for port 80 and port 443 alike.
3. `CONTENT_LENGTH` is absent for a request with no body, where the count of bytes received is 0.
4. The 500 for an exception before the head is written by the adapter, so that `rack.response_finished` runs after the answer. The adapter gives the exception to `on_error`, which `tana serve` sets to the error hook of the server.
5. The Tempfile spill has no limit of its own: the server ends a body above `Config#max_body_size` (`LIMIT-BODY`, 413), and the read of the adapter then raises.
6. `rack.input` is present for each request, with or without a body.
7. `Tana::Request#form`, `Tana::Server::Uploads` and the app-data parsers are not used: a Rack app parses with Rack.
8. `tana serve FILE.ru` loads the config file with `Rack::Builder` and needs the rack gem on that path alone; `--lint` wraps the app in `Rack::Lint`.

## Rails

`test/integration/test_rails.rb` serves a Rails 8.1.4.1 app in one file (`test/integration/rails/config.ru`, `action_controller/railtie`) through `tana serve` and drives it with the HTTP/2 test client. The app runs outside the bundle of Tana, and the test is skipped when rails does not load. Covered:

- Routing and query params, with `request.scheme`, `ssl?`, `host`, `port` and `remote_ip`: `rack.url_scheme` is `http`, and Rails takes `https` from `X-Forwarded-Proto` and the client address from `X-Forwarded-For` (the peer on the UNIX socket is in `trusted_proxies` of the app).
- A urlencoded form with nested and array params, and a JSON body.
- A multipart upload of 3.6 MB with a `content-length` field, streamed through `rack.input`, and the same upload with no `content-length`, which the adapter reads to a Tempfile so that Rails gets `CONTENT_LENGTH`.
- The cookie session and a second cookie: one `set-cookie` field per value, and the joined `cookie` field of the next request.
- `ActionController::Live` streaming, `send_file`, a redirect (`location` with the authority of the request), 204, HEAD, a 500 from an exception and a 404.


### Active Record and the threads of the pool

`test/integration/test_rails_active_record.rb` runs a generated app with Active Record on SQLite, with as many pool connections as Tana has slots. No request got `ActiveRecord::ConnectionTimeoutError`.

Action Cable is in `policy/action_cable.md`. Not covered: the asset pipeline, a Rack handler so that `rails server` starts Tana (open), and a generated app in production mode (`force_ssl` and `assume_ssl` behind a proxy).

## Unverified

- `Rack::Lint` checks the env and the response of the app; the behavior of the server around them (the close of the body on each path, the order of `rack.response_finished`) is covered by the tests of Tana alone.

The adapter trims spaces and tabs from the edges of each response field value. CR and LF are rejected before trimming. A matching `rack.protocol` WebSocket response explicitly accepts the upgrade.
