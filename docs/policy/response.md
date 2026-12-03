# Response policy

This document covers Tana's rules for response trailers, server-sent events (SSE), and file delivery.

## Trailers and streaming

`RESPONSE-TRAILER-FIELD` rejects fields that affect framing, routing, authentication, caching, or payload interpretation, including `content-length`, `host`, `set-cookie`, and `content-encoding`.

When an application sets trailers on a response with a body, `deliver` validates the trailer fields before sending the response head and strips `Content-Length` so HTTP/1.1 can switch to chunked framing. HTTP/2 sends trailers in a trailing `HEADERS` frame, while HTTP/1.0 cannot carry trailers.

Server-sent events use UTF-8, though the SSE writer also accepts binary strings containing valid UTF-8 bytes. `SSE-FIELD` rejects invalid UTF-8 text, line breaks in `event` or `id` fields, and NUL bytes in `id`. `SSE-RETRY` requires a non-negative integer retry interval, and `SSE-CLOSED` rejects writes after the stream has been closed.

## Cookies

`set_cookie` and `delete_cookie` raise `Tana::Error` before adding a field if validation fails.

* `SET-COOKIE-NAME` requires a nonempty HTTP token.
* `SET-COOKIE-VALUE` accepts the unquoted cookie octets in [RFC 6265 section 4.1.1](https://www.rfc-editor.org/rfc/rfc6265.html#section-4.1.1). An empty value is valid.
* `SET-COOKIE-ATTRIBUTE` checks for an absolute path of printable ASCII without semicolons, an optional ASCII domain with valid labels, a nonnegative integer lifetime in seconds, and a supported SameSite setting.
* `SET-COOKIE-SECURE` requires `secure: true` for `same_site: :none`, `partitioned: true`, and the `__Secure-` and `__Host-` prefixes. Tana checks prefixes case-insensitively. The `__Host-` prefix also requires `Path=/` and forbids `Domain`.

## File delivery

`SEND-FILE-DISPOSITION` requires the disposition to be a single HTTP token. A request with `Range` selects the original file. Precompressed files use a separate weak ETag for each content coding.

`send_file` serves regular files only. `SENDFILE-NOT-FILE` rejects special files, final symlinks, and paths escaping the configured root. Files are opened in nonblocking mode while refusing final symlinks, and Tana compares the device and inode before and after opening. When using `root:`, callers should pass relative paths without `..` or symlinked subdirectories, and parent directories must be protected against concurrent replacement by untrusted writers.

Precondition handling follows RFC 9110:

* A failed `If-Match` or `If-Unmodified-Since` precondition returns 412. `If-Match` takes precedence over `If-Unmodified-Since` and requires a strong match or `*`.
* `If-None-Match` takes precedence over `If-Modified-Since`, and a match on `GET` or `HEAD` returns 304.
* An `If-Match` or `If-None-Match` list longer than 1,024 bytes matches no entity tag.
* Invalid calendar dates in conditional headers are ignored.

Byte ranges apply to `GET` requests only. `If-Range` requires a matching strong ETag; because Tana's default ETag is weak and `Last-Modified` has one-second resolution, any date or weak validator in `If-Range` results in a full 200 response. For downloads with non-ASCII filenames, Tana emits both an ASCII fallback `filename` and a UTF-8 `filename*` parameter.
