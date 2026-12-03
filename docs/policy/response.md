# Response policy

This policy specifies Tana's response validation rules for trailers, Server-Sent Events (SSE), `Set-Cookie` helpers, and file delivery.

## Trailers and streaming

`RESPONSE-TRAILER-FIELD` rejects trailers that alter framing, routing, authentication, caching, or content decoding (including `content-length`, `host`, `set-cookie`, and `content-encoding`). When trailers accompany a buffered `deliver` call, Tana validates them before sending the response head and omits `Content-Length` on HTTP/1.1 so the response uses chunked framing (HTTP/2 sends a trailing `HEADERS` frame, while HTTP/1.0 omits trailers).

SSE streams validate UTF-8 (including `BINARY`-tagged strings containing valid UTF-8 bytes). `SSE-FIELD` rejects invalid UTF-8, CR/LF in `event` or `id`, and NUL bytes in `id`. `SSE-RETRY` requires a non-negative integer retry interval, and `SSE-CLOSED` rejects writes after closure.

## Cookies

`set_cookie` and `delete_cookie` validate inputs and raise `Tana::Error` before mutating response headers:

* `SET-COOKIE-NAME`: requires a non-empty HTTP token.
* `SET-COOKIE-VALUE`: requires unquoted cookie octets per [RFC 6265 section 4.1.1](https://www.rfc-editor.org/rfc/rfc6265.html#section-4.1.1) (empty values are allowed).
* `SET-COOKIE-ATTRIBUTE`: requires an absolute printable-ASCII `path:` without `;`, valid ASCII `domain:` labels when present, a non-negative integer `max_age:`, and a valid `same_site:` symbol.
* `SET-COOKIE-SECURE`: requires `secure: true` whenever `same_site: :none`, `partitioned: true`, or a case-insensitive `__Secure-` or `__Host-` prefix is used (`__Host-` also requires `path: "/"` and no `domain:`).

## File delivery

* `SEND-FILE-DISPOSITION`: requires `disposition:` to be a single HTTP token. Non-ASCII download filenames emit both an ASCII `filename` fallback and a UTF-8 `filename*` attribute.
* `SENDFILE-NOT-FILE`: restricts `send_file` to regular files, rejecting special files, final symlinks, and paths escaping `root:`. Tana opens files non-blockingly without following final symlinks and verifies matching device/inode numbers before and after opening (parent directories under `root:` must not be writable by untrusted users).
* **Preconditions (RFC 9110):** `If-Match` (strong match or `*`, taking precedence over `If-Unmodified-Since`) returns `412` on failure, while `If-None-Match` (taking precedence over `If-Modified-Since`) returns `304` on `GET`/`HEAD` matches. Tag lists over 1,024 bytes match nothing, and malformed dates are ignored.
* **Variants and ranges:** Precompressed sidecars use distinct weak ETags per encoding. Byte ranges apply to `GET` on the uncompressed file only, and `If-Range` requires a matching strong ETag (falling back to `200` for weak ETags or dates).
