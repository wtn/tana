# Native API and Spinel

In addition to Rack apps, Tana can run native Ruby applications directly against `Tana::Request` and `Tana::Response`, bypassing Rack environment hashes and middleware overhead. Native apps also compile with Spinel.

## Writing a native app

A native app file sets `Tana.app` to any object responding to `call(request, response)` and can adjust `Tana.config` (see [examples/app.rb](../../examples/app.rb)):

```ruby
class Hello
  def call(request, response)
    if request.path == "/"
      response["content-type"] = "text/plain; charset=utf-8"
      response.deliver("hello from #{request.authority}\n")
    else
      response.status = 404
      response.deliver("not found\n")
    end
  end
end

Tana.app = Hello.new
Tana.config.max_threads = 8
```

Run it with `tana serve examples/app.rb --h1 --port 9292`.

## `Tana::Request`

`Tana::Request` (`lib/tana/request.rb`) exposes raw request metadata and lazy parsers that validate input against Tana's field policies:

| Method | Returns |
|---|---|
| `request_method`, `scheme`, `authority`, `http_version` | HTTP method, `:scheme`, `:authority` (or `host`), and wire version (`"HTTP/2"`, `"HTTP/1.1"`, `"HTTP/1.0"`). |
| `target`, `path`, `query` | Raw `:path` target, portion before `?`, and portion after `?` (no percent-decoding). |
| `request[name]`, `fields` | Case-insensitive header lookup (`cookie` joined with `; `, repeated list headers joined with `, `). |
| `remote_address`, `hop_scheme`, `forwarded_host` | Client IP resolved by proxy trust, last-hop listener scheme (`"http"` or `"https"`), and trusted forwarded host. |
| `body`, `trailers` | `Tana::Body` reader (`read`, `length`) and request trailers (available after reading the body). |
| `query_params` | Parsed `Tana::Query` (`[]`, `values`) from `query` ([Query policy](../policy/query.md)). |
| `cookies`, `cookies_skipped` | Parsed `Tana::Cookie` (`[]`, `skipped`) ([Cookie policy](../policy/cookie.md)). |
| `content_type` | Parsed `Tana::FieldValue::ContentType` (`essence`, `boundary`, `utf8?`) ([Content-Type policy](../policy/content_type.md)). |
| `form(files = nil, max_length = ...)` | Parses `application/x-www-form-urlencoded` or `multipart/form-data` bodies into a `Tana::Query`. Pass a `Tana::Multipart::Sink` (such as `Tana::Server::Uploads.new` on CRuby) for file uploads; Tana closes the sink automatically when the request ends ([Multipart policy](../policy/multipart.md)). |
| `websocket?`, `protocol`, `websocket_protocols` | Extended `CONNECT` / WebSocket helpers ([WebSocket policy](../policy/websocket.md)). |
| `last_event_id` | Value of `last-event-id` sent by reconnecting `EventSource` clients. |

Standalone field-value parsers are also available under `Tana::FieldValue`: `Accept` ([Accept policy](../policy/accept.md)), `Range` ([Range policy](../policy/range.md)), `ContentType`, `ContentDisposition` ([Content-Disposition policy](../policy/content_disposition.md)), `Forwarded`, and `XForwardedFor`. If an app does not rescue a `Tana::Error` raised by these parsers, the server automatically answers with `400` (or `415` for `REQUEST-CHARSET`) and the rule id as the body before the response head is sent.

## `Tana::Response`

`Tana::Response` (`lib/tana/response.rb`) supports buffered responses, chunked or HTTP/2 streaming, informational responses, trailers, file delivery, SSE, and WebSockets:

* Buffered delivery: set `response.status`, set headers with `response["content-type"] = ...` (or `response.add("set-cookie", ...)` for repeated headers), and call `response.deliver(body)` to set `content-length` and write head plus body together.
* Streaming: call `response.write(chunk)` repeatedly and finish with `response.finish`. Check `response.cancelled?` to stop work early if the client disconnects.
* Informational responses and trailers: call `response.informational(103, fields)` before sending the final head, or populate `response.trailers["grpc-status"] = "0"` before calling `finish` (or `deliver`).
* Lifecycle hooks: register a cleanup callback with `response.on_finish(callable)`.

See [Fields policy](../policy/fields.md) and [Response policy](../policy/response.md) for response validation rules.

## Response cookies

Call `set_cookie` or `delete_cookie` before the first response write. Each call adds a separate `Set-Cookie` field. The request's cookies stay unchanged.

```ruby
response.set_cookie(
  "__Host-session", token, max_age: 86_400,
  secure: true, http_only: true, same_site: :lax,
)
response.delete_cookie("old_session", path: "/app", domain: "example.org", secure: true)
```

The default path is `/`. Omit `domain:` for a host-only cookie and `max_age:` for a session cookie. Deletion sets `Max-Age=0`. Use the original path, domain and partition settings when deleting. The flags `secure:`, `http_only:` and `partitioned:` default to false. Omit `same_site:` to leave it unspecified, or pass `:lax`, `:strict` or `:none`.

Tana writes the value as provided. Encode arbitrary data first, for example with URL-safe Base64. See [Response policy](../policy/response.md#cookies) for validation rules.

## File delivery (`send_file`)

`response.send_file(path, ...)` streams regular files in bounded memory (using zero-copy transport streaming when available) with automatic MIME type detection, `ETag`, `Last-Modified`, `X-Content-Type-Options: nosniff`, conditional `GET`/`HEAD` (`304` and `412`), and byte ranges (`206` and `416`):

```ruby
response.send_file(
  "reports/summary.pdf",
  root: "/srv/downloads",
  request: request,
  filename: "summary.pdf",
  disposition: "attachment",
  precompressed: true,
)
```

When `root:` is set, `path` must be a relative path without `..` or symlinked directories (`SENDFILE-NOT-FILE`). Setting `precompressed: true` serves matching `.zst`, `.br`, or `.gz` sidecar files when accepted by the client and adds `Vary: accept-encoding`. A request with `Range` uses the original file. See [Response policy](../policy/response.md) for precondition and `If-Range` rules.

## Server-Sent Events (`Tana::SSE`)

Call `response.sse` with a block (which closes the stream automatically on return) or without a block for manual lifecycle control:

```ruby
response.sse do |stream|
  stream.event("connected", event: "status", id: "1", retry_ms: 3000)
  until stream.cancelled? || stream.draining?
    update = updates.pop(timeout: 0.5)
    stream.event(update) if update
  end
  stream.retry(1000) if stream.draining? && !stream.cancelled?
end
```

`response.draining?` and `stream.draining?` become true when the server starts draining or stopping. The client may still be connected. Use a bounded wait on the application's queue so the handler can check again before the shutdown deadline.

Each `event` formats multiline data into consecutive `data:` lines and writes one HTTP/2 `DATA` frame or HTTP/1.1 chunk. See [Response policy](../policy/response.md) for `SSE-FIELD`, `SSE-RETRY`, and `SSE-CLOSED`.

## WebSockets (`Tana::WebSocket`)

Check `request.websocket?` and call `response.accept_websocket(request, protocol = nil, max_message_size = ..., extension = nil)` to obtain a `Tana::WebSocket::Connection`:

```ruby
if request.websocket?
  ws = response.accept_websocket(request)
  while (message = ws.read)
    ws.write(message)
  end
end
```

`socket.pending_bytes` returns a snapshot of framed bytes still in the WebSocket outbox, including any unsent part of a frame. It excludes bytes handed off to the transport or kernel. A broadcaster can use this count to skip replaceable updates for a slow client. Other writers can change the count before the next enqueue, so check the return value of `enqueue` too.

To negotiate `permessage-deflate` (RFC 7692), require `tana/websocket/deflate` and pass `Tana::WebSocket::Deflate.negotiate(request["sec-websocket-extensions"])` as the fourth argument. Use `write` and `write_binary` for backpressure-driven sending, or `enqueue` and `enqueue_binary` for non-blocking broadcasts bounded by `max_pending_bytes`. See [WebSocket policy](../policy/websocket.md) for keepalive, close codes, and framing rules.

## Spinel compilation

Tana's core HTTP/2 engine, HTTP/1.1 parser, field-value parsers, `Tana::Server`, `Tana::Server::TLS`, `Tana::SendFile`, `Tana::SSE`, and `Tana::WebSocket` are written with RBS type annotations and compile with Spinel.

CRuby-only components that stay outside the Spinel build:

* `Tana::Rack::Adapter` and `Rackup::Handler::Tana` (use `Hash`-based Rack environments and `Tempfile`).
* `Tana::ActionCable` (depends on Rails and Action Cable).
* `Tana::Server::Reactor` and `Tana::Server::Cluster` (rely on CRuby `Fiber::Scheduler` and `fork`).
* `Tana::Server::Uploads` (requires `tempfile`).

See [Testing](../development/testing.md) for running `bundle exec rake spinel` to compile the Spinel drivers and check type widening.
