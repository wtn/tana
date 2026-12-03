# Policy

Each file in this directory specifies the rules for one parser or server component. It records the underlying standard rules, where Tana is narrower or wider than those standards, the implementation choices made, and what remains unverified.

| File | Covers |
|---|---|
| [accept.md](accept.md) | `Accept` header parsing |
| [action_cable.md](action_cable.md) | Action Cable adapter |
| [connection.md](connection.md) | HTTP/2 connection, stream state, and flood limits |
| [content_disposition.md](content_disposition.md) | Multipart `Content-Disposition` parsing |
| [content_type.md](content_type.md) | `Content-Type` and `charset` parsing |
| [cookie.md](cookie.md) | `Cookie` parsing |
| [deployment.md](deployment.md) | Proxy boundaries, caching, worker budgets, and recovery |
| [fields.md](fields.md) | Header storage, combination, and response validation |
| [forwarded.md](forwarded.md) | `Forwarded` and `X-Forwarded-For` parsing |
| [frame.md](frame.md) | HTTP/2 frame validation |
| [http1.md](http1.md) | HTTP/1.1, chunked bodies, and WebSocket upgrades |
| [hpack.md](hpack.md) | HPACK encoding and decoding |
| [multipart.md](multipart.md) | `multipart/form-data` parsing and upload sinks |
| [query.md](query.md) | Query strings and URL-encoded forms |
| [rack.md](rack.md) | Rack 3 adapter and Rails integration |
| [range.md](range.md) | `Range` header parsing |
| [request_fields.md](request_fields.md) | HTTP/2 and HTTP/1.1 request field validation |
| [response.md](response.md) | Trailers, cookies, file delivery, and Server-Sent Events |
| [tls.md](tls.md) | TLS 1.3, ALPN, and PROXY protocol v2 |
| [websocket.md](websocket.md) | WebSocket framing, flow control, and `permessage-deflate` |

## Rule ids

The first file listed in each row defines the rule.

| Rule id | File |
|---|---|
| `ACCEPT-ELEMENTS` | `accept.md` |
| `ACCEPT-EMPTY-ELEMENT` | `accept.md` |
| `ACCEPT-LENGTH` | `accept.md` |
| `ACCEPT-QUOTED-STRING` | `accept.md` |
| `ACCEPT-QVALUE` | `accept.md` |
| `ACCEPT-SYNTAX` | `accept.md` |
| `CONNECTION-CONTINUATION` | `connection.md` |
| `CONNECTION-FIELD-BLOCK` | `connection.md` |
| `CONNECTION-PREFACE` | `connection.md` |
| `CONNECTION-PUSH-PROMISE` | `connection.md` |
| `CONTENT-DISPOSITION-LENGTH` | `content_disposition.md` |
| `CONTENT-DISPOSITION-NAME` | `content_disposition.md` |
| `CONTENT-DISPOSITION-PARAMETER` | `content_disposition.md` |
| `CONTENT-DISPOSITION-REPEATED` | `content_disposition.md` |
| `CONTENT-DISPOSITION-SYNTAX` | `content_disposition.md` |
| `CONTENT-DISPOSITION-TYPE` | `content_disposition.md` |
| `CONTENT-DISPOSITION-UTF8` | `content_disposition.md` |
| `CONTENT-TYPE-EMPTY-PARAMETER` | `content_type.md` |
| `CONTENT-TYPE-LENGTH` | `content_type.md` |
| `CONTENT-TYPE-OBS-TEXT` | `content_type.md` |
| `CONTENT-TYPE-PARAMETERS` | `content_type.md` |
| `CONTENT-TYPE-QUOTED-PAIR` | `content_type.md` |
| `CONTENT-TYPE-QUOTED-STRING` | `content_type.md` |
| `CONTENT-TYPE-REPEATED` | `content_type.md` |
| `CONTENT-TYPE-SYNTAX` | `content_type.md` |
| `DEPLOY-ASSET` | `deployment.md` |
| `DEPLOY-BUDGET` | `deployment.md` |
| `DEPLOY-DRAIN` | `deployment.md` |
| `DEPLOY-HTTPS` | `deployment.md` |
| `DEPLOY-METRICS` | `deployment.md` |
| `DEPLOY-PROXY` | `deployment.md` |
| `DEPLOY-PUBLIC` | `deployment.md` |
| `DEPLOY-RECYCLE` | `deployment.md` |
| `DEPLOY-REEXEC` | `deployment.md` |
| `DEPLOY-RESTART` | `deployment.md` |
| `DEPLOY-SENDFILE` | `deployment.md` |
| `DEPLOY-SNAPSHOT` | `deployment.md` |
| `DEPLOY-VARIANT` | `deployment.md` |
| `FIELDS-NAME` | `fields.md` |
| `FIELDS-PSEUDO-REPEATED` | `request_fields.md`, `fields.md` |
| `FIELDS-SINGLETON-REPEATED` | `fields.md`, `request_fields.md` |
| `FIELDS-VALUE` | `fields.md` |
| `FLOW-CONNECTION-WINDOW` | `connection.md` |
| `FLOW-STREAM-WINDOW` | `connection.md` |
| `FLOW-WINDOW-OVERFLOW` | `connection.md` |
| `FORWARDED-ELEMENTS` | `forwarded.md` |
| `FORWARDED-EMPTY-ELEMENT` | `forwarded.md` |
| `FORWARDED-EMPTY-PAIR` | `forwarded.md` |
| `FORWARDED-HOST` | `forwarded.md` |
| `FORWARDED-LENGTH` | `forwarded.md` |
| `FORWARDED-NODE` | `forwarded.md` |
| `FORWARDED-OBS-TEXT` | `forwarded.md` |
| `FORWARDED-PROTO` | `forwarded.md` |
| `FORWARDED-QUOTED-PAIR` | `forwarded.md` |
| `FORWARDED-QUOTED-STRING` | `forwarded.md` |
| `FORWARDED-REPEATED` | `forwarded.md` |
| `FORWARDED-SYNTAX` | `forwarded.md` |
| `FORWARDED-UNQUOTED` | `forwarded.md` |
| `FRAME-GOAWAY-SIZE` | `frame.md` |
| `FRAME-PADDING` | `frame.md` |
| `FRAME-PING-SIZE` | `frame.md` |
| `FRAME-PRIORITY-SIZE` | `frame.md` |
| `FRAME-RST-STREAM-SIZE` | `frame.md` |
| `FRAME-SETTINGS-ACK-SIZE` | `frame.md` |
| `FRAME-SETTINGS-SIZE` | `frame.md` |
| `FRAME-SHORT` | `frame.md` |
| `FRAME-SIZE-LIMIT` | `frame.md` |
| `FRAME-STREAM-NONZERO` | `frame.md` |
| `FRAME-STREAM-ZERO` | `frame.md` |
| `FRAME-WINDOW-UPDATE-SIZE` | `frame.md` |
| `FRAME-WINDOW-UPDATE-ZERO` | `frame.md` |
| `HPACK-HUFFMAN-EOS` | `hpack.md` |
| `HPACK-HUFFMAN-PADDING` | `hpack.md` |
| `HPACK-INDEX-RANGE` | `hpack.md` |
| `HPACK-INDEX-ZERO` | `hpack.md` |
| `HPACK-INTEGER-LENGTH` | `hpack.md` |
| `HPACK-INTEGER-RANGE` | `hpack.md` |
| `HPACK-INTEGER-TRUNCATED` | `hpack.md` |
| `HPACK-LIST-OVERFLOW` | `connection.md`, `hpack.md` |
| `HPACK-LIST-SIZE` | `connection.md`, `hpack.md` |
| `HPACK-STRING-LENGTH` | `hpack.md` |
| `HPACK-UPDATE-COUNT` | `hpack.md` |
| `HPACK-UPDATE-LIMIT` | `hpack.md` |
| `HPACK-UPDATE-MISSING` | `hpack.md` |
| `HPACK-UPDATE-POSITION` | `hpack.md` |
| `HTTP1-BODY` | `http1.md` |
| `HTTP1-CHUNK-CRLF` | `http1.md` |
| `HTTP1-CHUNK-SIZE` | `http1.md` |
| `HTTP1-CL-TE` | `http1.md` |
| `HTTP1-CONTENT-LENGTH` | `http1.md` |
| `HTTP1-EXPECT` | `http1.md` |
| `HTTP1-FIELD-NAME` | `http1.md` |
| `HTTP1-FIELD-VALUE` | `http1.md` |
| `HTTP1-FIELDS` | `http1.md` |
| `HTTP1-HEAD-LENGTH` | `http1.md` |
| `HTTP1-HOST` | `http1.md` |
| `HTTP1-LINE-END` | `http1.md` |
| `HTTP1-METHOD` | `http1.md` |
| `HTTP1-REQUEST` | `http1.md` |
| `HTTP1-REQUEST-LINE` | `http1.md` |
| `HTTP1-TARGET` | `http1.md` |
| `HTTP1-TRAILER-FIELDS` | `http1.md` |
| `HTTP1-TRAILER-LENGTH` | `http1.md` |
| `HTTP1-TRANSFER-ENCODING` | `http1.md` |
| `HTTP1-UPGRADE` | `http1.md` |
| `HTTP1-VERSION` | `http1.md` |
| `HTTP1-WEBSOCKET-KEY` | `http1.md` |
| `LIMIT-BODY` | `rack.md`, `fields.md` |
| `LIMIT-CONCURRENT-STREAMS` | `connection.md` |
| `LIMIT-CONTINUATION-FRAMES` | `connection.md` |
| `LIMIT-EMPTY-FRAMES` | `connection.md` |
| `LIMIT-FIELD-BLOCK` | `connection.md` |
| `LIMIT-MESSAGE-BUFFER` | `websocket.md` |
| `LIMIT-PINGS` | `connection.md` |
| `LIMIT-REFUSALS` | `connection.md` |
| `LIMIT-REFUSED-HEADERS` | `connection.md` |
| `LIMIT-RESETS` | `connection.md` |
| `LIMIT-SETTINGS` | `connection.md` |
| `LIMIT-WINDOW-UPDATES` | `connection.md` |
| `MULTIPART-BOUNDARY` | `multipart.md` |
| `MULTIPART-BOUNDARY-PARAMETER` | `multipart.md` |
| `MULTIPART-DISPOSITION` | `multipart.md` |
| `MULTIPART-EPILOGUE` | `multipart.md` |
| `MULTIPART-FIELD-LENGTH` | `multipart.md` |
| `MULTIPART-FIELD-UTF8` | `multipart.md` |
| `MULTIPART-FILE` | `multipart.md` |
| `MULTIPART-FILE-LENGTH` | `multipart.md` |
| `MULTIPART-FILE-NAME` | `multipart.md` |
| `MULTIPART-FILES` | `multipart.md` |
| `MULTIPART-FORM-LENGTH` | `multipart.md` |
| `MULTIPART-HEADER` | `multipart.md` |
| `MULTIPART-HEADER-FOLD` | `multipart.md` |
| `MULTIPART-HEADER-REPEATED` | `multipart.md` |
| `MULTIPART-HEADERS` | `multipart.md` |
| `MULTIPART-PARTS` | `multipart.md` |
| `MULTIPART-PREAMBLE` | `multipart.md` |
| `MULTIPART-STATE` | `multipart.md` |
| `MULTIPART-TRANSFER-ENCODING` | `multipart.md` |
| `MULTIPART-TRUNCATED` | `multipart.md` |
| `PROXY-ADDRESS` | `forwarded.md` |
| `PROXY-V2` | `tls.md` |
| `PROXY-V2-TIMEOUT` | `tls.md` |
| `QUERY-FORM-LENGTH` | `query.md` |
| `QUERY-FORM-PAIRS` | `query.md` |
| `QUERY-LENGTH` | `query.md` |
| `QUERY-PAIRS` | `query.md` |
| `QUERY-UTF8` | `query.md` |
| `RACK-CONNECT-UNACCEPTED` | `rack.md` |
| `RANGE-INVALID` | `range.md` |
| `RANGE-LENGTH` | `range.md` |
| `RANGE-POSITION` | `range.md` |
| `RANGE-SYNTAX` | `range.md` |
| `REQUEST-AUTHORITY-SYNTAX` | `request_fields.md` |
| `REQUEST-AUTHORITY-USERINFO` | `request_fields.md` |
| `REQUEST-CHARSET` | `content_type.md` |
| `REQUEST-CONNECT` | `request_fields.md` |
| `REQUEST-CONNECT-PLAIN` | `request_fields.md` |
| `REQUEST-CONNECTION-FIELD` | `request_fields.md` |
| `REQUEST-CONTENT-LENGTH` | `request_fields.md` |
| `REQUEST-CONTENT-LENGTH-MISMATCH` | `request_fields.md` |
| `REQUEST-EXPECT` | `fields.md` |
| `REQUEST-FIELD-NAME` | `request_fields.md` |
| `REQUEST-FIELD-UNDERSCORE` | `request_fields.md` |
| `REQUEST-FIELD-VALUE` | `request_fields.md` |
| `REQUEST-FIELD-WHITESPACE` | `request_fields.md` |
| `REQUEST-HOST-MISMATCH` | `request_fields.md` |
| `REQUEST-HOST-MISSING` | `request_fields.md` |
| `REQUEST-METHOD` | `request_fields.md` |
| `REQUEST-PATH-EMPTY` | `request_fields.md` |
| `REQUEST-PATH-FORM` | `request_fields.md` |
| `REQUEST-PSEUDO-MISSING` | `request_fields.md` |
| `REQUEST-PSEUDO-ORDER` | `request_fields.md` |
| `REQUEST-PSEUDO-UNKNOWN` | `request_fields.md` |
| `REQUEST-SCHEME` | `request_fields.md` |
| `REQUEST-TE` | `request_fields.md` |
| `REQUEST-TRAILER-FIELD` | `request_fields.md` |
| `REQUEST-TRAILER-PSEUDO` | `request_fields.md` |
| `REQUEST-TRAILERS-OPEN` | `connection.md` |
| `REQUEST-TRAILERS-TUNNEL` | `connection.md` |
| `RESPONSE-CONNECTION-FIELD` | `fields.md` |
| `RESPONSE-CONTENT-LENGTH` | `fields.md`, `rack.md` |
| `RESPONSE-FINISHED` | `fields.md` |
| `RESPONSE-HEAD-SENT` | `fields.md` |
| `RESPONSE-STATUS` | `fields.md` |
| `RESPONSE-TRAILER-FIELD` | `response.md` |
| `RESPONSE-WEBSOCKET-FIELD` | `websocket.md` |
| `RESPONSE-WEBSOCKET-PROTOCOL` | `websocket.md` |
| `SEND-FILE-DISPOSITION` | `response.md` |
| `SENDFILE-NOT-FILE` | `response.md` |
| `SET-COOKIE-ATTRIBUTE` | `response.md` |
| `SET-COOKIE-NAME` | `response.md` |
| `SET-COOKIE-SECURE` | `response.md` |
| `SET-COOKIE-VALUE` | `response.md` |
| `SETTINGS-ENABLE-PUSH` | `frame.md` |
| `SETTINGS-INITIAL-WINDOW-SIZE` | `frame.md` |
| `SETTINGS-MAX-FRAME-SIZE` | `frame.md` |
| `SETTINGS-NO-RFC7540-PRIORITIES` | `frame.md` |
| `SLOW-CONSUMER` | `websocket.md` |
| `SSE-CLOSED` | `response.md` |
| `SSE-FIELD` | `response.md` |
| `SSE-RETRY` | `response.md` |
| `STREAM-CANCELLED` | `connection.md` |
| `STREAM-CLOSED` | `connection.md` |
| `STREAM-ID` | `connection.md` |
| `STREAM-IDLE` | `connection.md` |
| `TIMEOUT-BODY` | `http1.md` |
| `TIMEOUT-HEADERS` | `connection.md` |
| `TIMEOUT-MESSAGE` | `websocket.md` |
| `TIMEOUT-SETTINGS-ACK` | `connection.md` |
| `TIMEOUT-TUNNEL` | `websocket.md` |
| `TIMEOUT-WRITE` | `connection.md` |
| `TLS-CERTIFICATE` | `tls.md` |
| `WEBSOCKET-CLOSE` | `websocket.md` |
| `WEBSOCKET-CLOSED` | `websocket.md` |
| `WEBSOCKET-CONTINUATION` | `websocket.md` |
| `WEBSOCKET-CONTROL-FRAGMENTED` | `websocket.md` |
| `WEBSOCKET-CONTROL-LENGTH` | `websocket.md` |
| `WEBSOCKET-DEFLATE` | `websocket.md` |
| `WEBSOCKET-EXTENSIONS` | `websocket.md` |
| `WEBSOCKET-LENGTH` | `websocket.md` |
| `WEBSOCKET-MASK` | `websocket.md` |
| `WEBSOCKET-MESSAGE-LENGTH` | `websocket.md` |
| `WEBSOCKET-OPCODE` | `websocket.md` |
| `WEBSOCKET-PROTOCOL` | `websocket.md` |
| `WEBSOCKET-RSV` | `websocket.md` |
| `WEBSOCKET-SLOW-CONSUMER` | `action_cable.md`, `websocket.md` |
| `WEBSOCKET-UTF8` | `websocket.md` |
| `WEBSOCKET-VERSION` | `http1.md`, `websocket.md` |
| `XFF-ADDRESS` | `forwarded.md` |
| `XFF-ELEMENTS` | `forwarded.md` |
| `XFF-EMPTY-ELEMENT` | `forwarded.md` |
| `XFF-LENGTH` | `forwarded.md` |
