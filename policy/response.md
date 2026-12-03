# Response policy

## Trailers and streaming

When the app sets trailers on a response with a body, `deliver` checks the trailer fields before sending the head and removes Content-Length so HTTP/1.1 can use chunked framing. HTTP/2 sends a trailing HEADERS frame. HTTP/1.0 cannot carry trailers.

Server-sent events use UTF-8. The writer accepts binary strings containing UTF-8 bytes. `SSE-FIELD` rejects invalid text, line breaks in event or id fields and NUL in an id. `SSE-RETRY` rejects negative intervals. `SSE-CLOSED` rejects writes after close.

## File delivery

`send_file` accepts a regular file. `SENDFILE-NOT-FILE` rejects special files, final symlinks and paths outside the selected root. Opening uses nonblocking mode and refuses a final symlink. Tana compares the device and inode before and after opening. With `root:`, use a relative path without `..` or symlinked subdirectories. Keep parent directories protected from concurrent replacement by untrusted writers.

A failed If-Match or If-Unmodified-Since precondition produces 412. If-Match takes precedence over If-Unmodified-Since and requires a strong match or `*`. If-None-Match takes precedence over If-Modified-Since. A match on GET or HEAD produces 304. Invalid calendar dates are ignored.

Range applies only to GET. If-Range requires a matching strong ETag. The default ETag is weak and Last-Modified has one-second resolution. A date or weak validator requests a full response. Non-ASCII download filenames include an ASCII fallback and a UTF-8 `filename*` parameter.
