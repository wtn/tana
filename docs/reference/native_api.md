# Native API and Spinel

Alongside Rack applications, Tana runs native Ruby applications directly against `Tana::Request` and `Tana::Response`. Native applications avoid Rack environment hashes and middleware allocations, and compile to native binaries with Spinel.

## Writing a native app

A native application assigns `Tana.app` to an object responding to `call(request, response)` and can adjust `Tana.config` (see [examples/app.rb](../../examples/app.rb)):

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

Start it with `tana serve examples/app.rb --h1 --port 9292`.

## `Tana::Request`

`Tana::Request` (`lib/tana/request.rb`) exposes request metadata and lazy field parsers that enforce Tana's input policies:

| Method | Returns |
|---|---|
| `request_method`, `scheme`, `authority`, `http_version` | HTTP method, `:scheme`, `:authority` (or `host`), and wire version (`"HTTP/2"`, `"HTTP/1.1"`, or `"HTTP/1.0"`). |
| `target`, `path`, `query` | Raw `:path` target, substring before `?`, and substring after `?` (without percent-decoding). |
| `request[name]`, `fields` | Case-insensitive header lookup (`cookie` joined with `; `, repeated list headers joined with `, `). |
| `remote_address`, `hop_scheme`, `forwarded_host` | Trusted client IP, last-hop scheme (`"http"` or `"https"`), and trusted forwarded host. |
| `body`, `trailers` | `Tana::Body` reader (`read`, `length`) and request trailers (available after reading the body). |
| `query_params` | Parsed `Tana::Query` (`[]`, `values`) from `query` ([Query policy](../policy/query.md)). |
| `cookies`, `cookies_skipped` | Parsed `Tana::Cookie` (`[]`, `skipped`) ([Cookie policy](../policy/cookie.md)). |
| `content_type` | Parsed `Tana::FieldValue::ContentType` (`essence`, `boundary`, `utf8?`) ([Content-Type policy](../policy/content_type.md)). |
| `form(files = nil, max_length = ...)` | Parses URL-encoded or `multipart/form-data` bodies into `Tana::Query`. Pass a `Tana::Multipart::Sink` (such as `Tana::Server::Uploads.new` on CRuby) to accept file uploads; Tana closes the sink when the request ends ([Multipart policy](../policy/multipart.md)). |
| `websocket?`, `protocol`, `websocket_protocols` | Extended `CONNECT` and WebSocket helpers ([WebSocket policy](../policy/websocket.md)). |
| `last_event_id` | `last-event-id` header value sent by reconnecting `EventSource` clients. |

Standalone header parsers are also available under `Tana::FieldValue`: `Accept` ([Accept policy](../policy/accept.md)), `Range` ([Range policy](../policy/range.md)), `ContentType`, `ContentDisposition` ([Content-Disposition policy](../policy/content_disposition.md)), `Forwarded`, and `XForwardedFor`. Unhandled `Tana::Error` exceptions raised by these parsers before the response head is sent automatically return `400` (or `415` for `REQUEST-CHARSET`) with the rule id as the body.

## `Tana::Response`

`Tana::Response` (`lib/tana/response.rb`) handles buffered delivery, streaming, informational heads, trailers, file serving, SSE, and WebSockets:

* **Buffered delivery:** set `response.status` and headers (`response["content-type"] = ...`, or `response.add("set-cookie", ...)` for repeated fields), then call `response.deliver(body)` to set `content-length` and write the head and body together.
* **Streaming:** call `response.write(chunk)` repeatedly and close with `response.finish`. Check `response.cancelled?` to stop generating data early if the client disconnects.
* **Informational heads and trailers:** call `response.informational(103, fields)` before sending the final head, or populate `response.trailers["grpc-status"] = "0"` before calling `finish` or `deliver`.
* **Lifecycle hooks:** register cleanup callbacks with `response.on_finish(callable)`.

See [Fields policy](../policy/fields.md) and [Response policy](../policy/response.md) for response validation rules.

## Response cookies

Call `set_cookie` or `delete_cookie` before the first response write. Each call appends an independent `Set-Cookie` header without mutating `request.cookies`:

```ruby
response.set_cookie(
  "__Host-session", token, max_age: 86_400,
  secure: true, http_only: true, same_site: :lax,
)
response.delete_cookie("old_session", path: "/app", domain: "example.org", secure: true)
```

`path:` defaults to `/`. Omit `domain:` for host-only cookies and `max_age:` for session cookies. `delete_cookie` sets `Max-Age=0`, so pass the original `path:`, `domain:`, and `partitioned:` attributes when deleting. `secure:`, `http_only:`, and `partitioned:` default to `false`, and `same_site:` accepts `:lax`, `:strict`, or `:none` (omitted when unset).

Because Tana writes cookie values verbatim without escaping, encode arbitrary binary or structured values beforehand (for example, with URL-safe Base64). See [Response policy](../policy/response.md#cookies) for cookie validation rules.

## File delivery (`send_file`)

`response.send_file(path, ...)` streams regular files in bounded memory with MIME detection, `ETag`, `Last-Modified`, `X-Content-Type-Options: nosniff`, conditional `GET`/`HEAD` (`304` and `412`), and byte ranges (`206` and `416`):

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

When `root:` is provided, `path` must be relative without `..` segments or symlinked directories (`SENDFILE-NOT-FILE`). Setting `precompressed: true` serves matching `.zst`, `.br`, or `.gz` sidecar files when accepted by the client and adds `Vary: accept-encoding`, while `Range` requests always serve slices of the uncompressed file. See [Response policy](../policy/response.md) for precondition and `If-Range` rules.

## Server-Sent Events (`Tana::SSE`)

Call `response.sse` with a block (closing the stream automatically on return) or without a block for manual control:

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

`response.draining?` and `stream.draining?` turn `true` when the server begins draining or stopping, even while the client remains connected. Use a bounded queue timeout so the loop can exit before `drain_timeout` expires. Each `event` splits multiline text across consecutive `data:` lines and flushes one HTTP/2 `DATA` frame or HTTP/1.1 chunk.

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

Use `write` and `write_binary` for backpressure-driven writes, or `enqueue` and `enqueue_binary` for non-blocking broadcasts bounded by `max_pending_bytes`. `ws.pending_bytes` returns a snapshot of framed bytes waiting in the WebSocket outbox (excluding transport and kernel buffers), allowing broadcasters to drop replaceable updates for slow readers. In multi-writer code, always check `enqueue`'s boolean return value as well.

To enable `permessage-deflate` (RFC 7692), require `tana/websocket/deflate` and pass `Tana::WebSocket::Deflate.negotiate(request["sec-websocket-extensions"])` as the fourth argument to `accept_websocket`. See [WebSocket policy](../policy/websocket.md) for framing and keepalive rules.

## Spinel compilation

Tana's HTTP/2 engine, HTTP/1.1 parser, field-value parsers, `Tana::Server`, `Tana::Server::TLS`, `Tana::SendFile`, `Tana::SSE`, and `Tana::WebSocket` carry RBS type annotations and compile with Spinel.

The following components rely on CRuby-only features and remain outside Spinel builds:

* `Tana::Rack::Adapter`, `Tana::Rack::Builder`, and `Rackup::Handler::Tana` (`Hash`-based Rack environments, `.ru` evaluation, and `Tempfile`).
* `Tana::ActionCable` (Rails and Action Cable).
* `Tana::Server::Reactor` and `Tana::Server::Cluster` (CRuby `Fiber::Scheduler` and `fork`).
* `Tana::Server::Uploads` (`tempfile`).

Run `bundle exec rake spinel` to compile the Spinel test drivers and verify type-slot widening (see [Testing](../development/testing.md)).
