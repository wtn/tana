# Wire captures

Observed on 2026-12-03 on arm64 macOS (Darwin 27.2.0) with `ruby test/captures/tool/capture.rb all`.

Versions: curl 8.7.1 (libcurl 8.7.1, nghttp2 1.69.0), HAProxy 3.5.0-cf7df90, nginx 1.31.10, Google Chrome 158.0.8127.108 (headless).

## Setup

`capture.rb` runs a cleartext HTTP/2 server on 127.0.0.1:47380 and records the frames the peer sends. The peer is curl with `--http2-prior-knowledge`, or HAProxy (`server app 127.0.0.1:47380 proto h2`, frontend on 47381), or nginx (`proxy_http_version 2`, frontend on 47382). The proxies are driven with curl over HTTP/1.1 and over HTTP/2 prior knowledge, and in the `repeat` scenario with raw HTTP/1.1 and raw HTTP/2 requests written by the script. The generated proxy configs are in `tmp/captures/`.

The capture server advertises `SETTINGS_ENABLE_CONNECT_PROTOCOL=1` and leaves the other settings at their defaults (initial window 65535, max frame size 16384). It sends a connection and a stream `WINDOW_UPDATE` for each DATA frame it receives. It answers a request with `:status 200`, `content-length: 2` and a DATA frame `ok`. In the `bare` scenario it answers with one HEADERS frame that carries END_STREAM.

A `# ack header_table_size N` line follows the SETTINGS ACK frame line that acknowledged the SETTINGS frame of ours with that value. A `# request:` line precedes the HEADERS frame of a request and names the driver request that was pending at that moment. The `parallel` files have no `# request:` lines.

The files change between runs in these respects: which backend connection HAProxy picks for a request, the sizes of the DATA frames in the uploads, and whether Chrome's favicon request shares the connection of the page request.

## :authority, host and :scheme

curl sends `:method`, `:scheme`, `:authority`, `:path` in that order, and no `host` field. `:scheme` is `http`. With `-H "host: a.example" -H "host: b.example"` curl sends `:authority: a.example` and drops the second value.

HAProxy depends on the protocol the client spoke. For a client that spoke HTTP/1.1, HAProxy sends `:method`, `:scheme`, `:path` and a `host` field, with no `:authority`, and `:scheme` is `https` although both hops are cleartext. For a client that spoke HTTP/2, HAProxy sends `:method`, `:scheme: http`, `:authority`, `:path` and no `host` field. For a WebSocket upgrade from an HTTP/1.1 client, HAProxy sends `:method: CONNECT`, `:scheme: https`, `:authority`, `:path`, `:protocol: websocket`. `option forwarded proto host for` appends `forwarded: proto=http;host="127.0.0.1:47381";for=127.0.0.1` as the last field, and `proto=` there is the scheme the client used.

nginx sends `:method`, `:scheme`, `:path`, `:authority` in that order and no `host` field, for HTTP/1.1 and HTTP/2 clients alike. `:scheme` is `http`. `:authority` is the client's Host or `:authority` because the config has `proxy_set_header Host $http_host`. Fields set with `proxy_set_header` come next, then `content-length` when present, then the client's fields.

Headless Chrome 158 to HAProxy over HTTP/1.1 (`chrome-plain.txt`) sends, after the pseudo-fields and `host`: `sec-ch-ua`, `sec-ch-ua-mobile`, `sec-ch-ua-platform`, `upgrade-insecure-requests`, `user-agent`, `accept`, `sec-fetch-site`, `sec-fetch-mode`, `sec-fetch-user`, `sec-fetch-dest`, `accept-encoding`, `accept-language`. Chrome then requests `/favicon.ico` with `referer` and `sec-fetch-dest: image`. This capture shows Chrome's field set as HAProxy forwards it. It does not show Chrome's own HTTP/2 framing, because Chrome speaks HTTP/2 only over TLS.

## SETTINGS and connection WINDOW_UPDATE

curl sends `MAX_CONCURRENT_STREAMS=100 INITIAL_WINDOW_SIZE=10485760 ENABLE_PUSH=0` and then `WINDOW_UPDATE` on stream 0 with increment 1048510465, before the first HEADERS frame.

HAProxy sends `ENABLE_PUSH=0 ENABLE_CONNECT_PROTOCOL=1 INITIAL_WINDOW_SIZE=16384 MAX_CONCURRENT_STREAMS=100`. With `tune.bufsize 65536` the SETTINGS frame is `INITIAL_WINDOW_SIZE=65488 MAX_CONCURRENT_STREAMS=100 MAX_FRAME_SIZE=65536` plus the same first two entries. HAProxy sends the connection `WINDOW_UPDATE` (increment 2147418114) after it has received the first response DATA frame, and a `WINDOW_UPDATE` of 2 on stream 0 after each later 2-byte response body. In `haproxy-bare.txt`, where no response has a DATA frame, HAProxy sends no `WINDOW_UPDATE`. On the CONNECT stream HAProxy sends a stream `WINDOW_UPDATE` of 1409024 after the 200 response.

nginx sends `HEADER_TABLE_SIZE=0 ENABLE_PUSH=0 INITIAL_WINDOW_SIZE=2147483647` and then `WINDOW_UPDATE` on stream 0 with increment 2147418112, before the first HEADERS frame.

None of the capture files contains a PRIORITY, RST_STREAM, PING or GOAWAY frame, and no HEADERS frame has the PADDED or PRIORITY flag.

## Huffman coding and the dynamic table

curl uses Huffman coding for most string values and uses the dynamic table: literals with incremental indexing for `:authority`, `user-agent`, `accept`, `content-type`, `cookie`, and indexed references (index 62 and up) in later requests. `:path` and `content-length` are literals without indexing, and `authorization` is a never-indexed literal. After the ack of `HEADER_TABLE_SIZE 0`, curl's next block starts with a dynamic table size update to 0 and uses literals without indexing. In `curl-resize.txt` the next block starts with two size updates, 0 and then 4096, and curl indexes again.

HAProxy uses no Huffman coding. HAProxy writes most fields as literals with incremental indexing (prefix `0x40`) and never sends an indexed reference to a dynamic entry, so the same request has the same block size each time. `forwarded` and other fields without a static name index are literals without indexing with a literal name. After the ack of `HEADER_TABLE_SIZE 0`, HAProxy's next block starts with a size update to 0 and still contains literals with incremental indexing. In `haproxy-resize.txt` HAProxy sends the size update to 0 and no update to 4096. The 22004-byte cookie is a literal with incremental indexing, so the decoder gets an insertion larger than the table.

nginx uses Huffman coding for names and for most values. nginx writes `:path` and `:authority` as literals with incremental indexing and the other fields as literals without indexing with a literal name, including `user-agent`, `accept`, `cookie` and `content-length`, which have static name indexes. nginx never sends an indexed reference to a dynamic entry. After the ack of `HEADER_TABLE_SIZE 0` (`nginx-table-size-0.txt`, `nginx-resize.txt`), nginx sends no dynamic table size update and keeps sending literals with incremental indexing. RFC 7541 section 4.2 requires the size update in that case, so a decoder that enforces the requirement would fail nginx's second block on a connection where the server advertised a table size below 4096.

## content-length on uploads

The payload is 1048576 bytes. "kept" means the field the client sent arrives unchanged.

curl direct, HTTP/2: `--data-binary @file` sends `content-length: 1048576`. `--data-binary @-` from stdin sends the same, because curl reads stdin to the end first. `-X POST -T -` from stdin sends no `content-length` and no `content-type`. `-H "Transfer-Encoding: chunked" --data-binary @file` sends no `content-length` and no `transfer-encoding` field, and the DATA frames carry the chunked encoding itself (1048807 bytes in that run; a 5-byte body arrives as `5\r\nhello\r\n0\r\n\r\n`). That last case is a curl 8.7.1 behavior and the body is not the file.

HAProxy keeps `content-length` when the client sent it, over HTTP/1.1 and HTTP/2. HAProxy adds no `content-length` when the client sent none: an HTTP/1.1 chunked upload arrives with 1048576 bytes of DATA (HAProxy removed the chunk framing) and no `content-length` or `transfer-encoding`; an HTTP/2 `-T -` upload arrives with no `content-length`. For the HTTP/1.1 `-T -` upload curl sent `Expect: 100-continue` and HAProxy forwarded `expect: 100-continue`.

nginx with `proxy_request_buffering off` keeps `content-length` when the client sent it and adds none when the client sent none, over HTTP/1.1 (chunked) and HTTP/2. nginx did not forward `expect`. nginx with `proxy_request_buffering on` (the default, under `/buffered/` in the config) sends `content-length` in each case, including the chunked and `-T -` uploads, with the number of body bytes it buffered.

nginx placed `content-length` before `user-agent`, ahead of the other client fields. HAProxy kept the client's field order.

The capture server sends a window update per DATA frame, and the senders fill the remaining window exactly, so short DATA frames appear between 16384-byte frames. In this run nginx sent 780 DATA frames under 16 bytes out of 2020 (many of 1, 2 or 3 bytes), curl 111 out of 457, and HAProxy 17 out of 713.

## Cookies

Three `cookie` headers from the client:

- curl direct sends three `cookie` fields: `a=1`, `b=2`, `c=3`.
- HAProxy forwards three `cookie` fields when the client spoke HTTP/1.1, and one field `a=1; b=2; c=3` when the client spoke HTTP/2.
- nginx forwards three `cookie` fields when the client spoke HTTP/1.1, and one field `a=1; b=2; c=3` when the client spoke HTTP/2.

One 22004-byte cookie (`big=` plus 22000 characters):

- curl direct sends a HEADERS frame of 16384 bytes with END_STREAM and without END_HEADERS, then one CONTINUATION frame of 1251 bytes with END_HEADERS. The block is 17635 bytes because of Huffman coding.
- HAProxy with the default `tune.bufsize` (16384) answers 431 to the HTTP/1.1 client and fails the HTTP/2 client (curl exit status 16, "Error in the HTTP2 framing layer"); the request does not reach the capture server. With `tune.bufsize 65536` HAProxy sends HEADERS 16384 bytes plus CONTINUATION 5730 bytes (22114 bytes, no Huffman coding). HAProxy advertised `MAX_FRAME_SIZE=65536` on that connection and still kept its frames to our 16384 limit.
- nginx with the default `large_client_header_buffers` (4 8k) answers 400 to the HTTP/1.1 client and fails the HTTP/2 client the same way as HAProxy. With `large_client_header_buffers 4 64k` nginx sends HEADERS 16384 bytes plus CONTINUATION 1313 bytes.

In the three cases END_STREAM is on the HEADERS frame and END_HEADERS is on the CONTINUATION frame.

## Repeated and odd fields

curl direct (`curl-repeat.txt`): two `accept`, two `x-forwarded-for`, two `content-type` and two `content-length: 2` each arrive as two fields. `x_under: 1` arrives as sent. `-H "x-space:   padded value  "` arrives as `padded value  `: curl removes the leading spaces and keeps the trailing spaces.

HAProxy 3.5.0 (`haproxy-repeat.txt`), same result for HTTP/1.1 and HTTP/2 clients unless stated:

- Two `accept`: forwarded as two fields.
- Two `x-forwarded-for`: forwarded as two fields.
- Two `content-type`: forwarded as two fields.
- Two `content-length` with the same value: forwarded as one `content-length: 2`.
- Two `content-length` with different values: HTTP/1.1 client gets 400; HTTP/2 client gets RST_STREAM with PROTOCOL_ERROR. Not forwarded.
- Two `Host` with the same value over HTTP/1.1: forwarded as one `host`.
- Two `Host` with different values over HTTP/1.1: 400, not forwarded.
- HTTP/2 `:authority` plus `host` with the same value: forwarded with `:authority` and no `host`.
- HTTP/2 `:authority` plus `host: other.example`: answered 200 and forwarded with `:authority` and no `host`. HAProxy dropped the differing `host` field.
- HTTP/2 `host` and no `:authority`: forwarded with `host` and no `:authority`.
- HTTP/2 two `host` fields with different values and no `:authority`: answered 200 and forwarded with the first `host` value.
- `x_under: 1`: forwarded as sent.
- Value with leading and trailing spaces: forwarded as `padded value`.

nginx 1.31.10 (`nginx-repeat.txt`):

- Two `accept`: forwarded as two fields.
- Two `x-forwarded-for`: forwarded as two fields.
- Two `content-type`: forwarded as two fields.
- Two `content-length`, same value or different values: 400 over HTTP/1.1 and `:status 400` over HTTP/2. Not forwarded.
- Two `Host` over HTTP/1.1, same value or different values: 400, not forwarded.
- HTTP/2 `:authority` plus `host` with the same value: forwarded with `:authority`.
- HTTP/2 `:authority` plus `host: other.example`: `:status 400`, not forwarded.
- HTTP/2 `host` and no `:authority`: forwarded with `:authority` set from `host`.
- HTTP/2 two `host` fields with different values and no `:authority`: `:status 400`, not forwarded.
- `x_under: 1`: the request is forwarded without the field (`underscores_in_headers` is off by default), over HTTP/1.1 and HTTP/2.
- Value with leading and trailing spaces: an HTTP/1.1 client's value arrives as `padded value`. An HTTP/2 client's value arrives as `  padded value  `, with the spaces.

Neither proxy joined repeated fields with `, `.

## Connection reuse and multiplexing

nginx, sequential requests (`nginx-plain.txt`): ten requests from two curl processes (one HTTP/1.1, one HTTP/2) used one upstream connection, streams 1 to 19.

nginx, bodyless first response (`nginx-bare.txt`): when the response is one HEADERS frame with END_STREAM, nginx closes the upstream connection after the response and opens a new connection for the next request: ten requests, ten connections, one stream each, and no SETTINGS ACK from nginx. In a side experiment (script variants, not kept) the same happened with `:status 204` and with `content-length: 0` on the HEADERS frame, and with a 1 s delay before the response. A response that ends with a DATA frame, including an empty DATA frame with END_STREAM, kept the connection. When the first response on a connection ended with a DATA frame and later responses were HEADERS with END_STREAM, the connection was kept for the ten requests. In the uploads the response is not the first thing nginx reads after its request, and nginx had sent its SETTINGS ACK during the request body. The pattern fits this reading: nginx closes the connection when a response completes while nginx's SETTINGS ACK is still unsent. A server behind nginx whose first response on a connection is a 204, a 304 or a response to HEAD would see one connection per request until a response with a DATA frame occurs.

nginx, concurrent requests (`nginx-parallel.txt`, responses delayed 0.5 s): `curl --parallel` with 4 URLs over one HTTP/2 client connection produced 4 upstream connections with one stream each (stream 1). The same 4 URLs over HTTP/1.1 (4 client connections) then reused the 4 idle upstream connections, one stream each (stream 3), and a third round over HTTP/2 again used the 4 connections, one stream each (stream 5). In total 4 upstream connections and 12 streams, with at most one open stream per upstream connection at a time. nginx 1.31.10 did not multiplex concurrent requests on one upstream connection in this setup (`keepalive 16`).

HAProxy (default `http-reuse safe`): requests of one client connection share a backend connection, and a later client connection can reuse an idle backend connection (`haproxy-plain.txt` has the HTTP/1.1 and the HTTP/2 curl run on connection 1, streams 1 to 19). The WebSocket upgrade got its own backend connection. In `haproxy-parallel.txt` the first round of 4 concurrent HTTP/2 streams opened 4 backend connections, the HTTP/1.1 round opened 4 more, and the third round put 4 concurrent streams on one existing backend connection (streams 3, 5, 7, 9). HAProxy does multiplex concurrent streams on a backend connection once the connection has been used.

## WebSocket through HAProxy

The HTTP/1.1 upgrade request arrives as an extended CONNECT: `:method: CONNECT`, `:scheme: https`, `:authority: 127.0.0.1:47381`, `:path: /cable`, `:protocol: websocket`, `sec-websocket-key`, `sec-websocket-version: 13`, `sec-websocket-protocol: chat`, `origin`, `forwarded`. The HEADERS frame has END_HEADERS and no END_STREAM. `upgrade` and `connection` are absent. After the capture server's `:status 200` HAProxy answered the client with `101 Switching Protocols`, and when the client closed, HAProxy sent an empty DATA frame with END_STREAM.

## Forms scenario

`ruby test/captures/tool/capture.rb <client> forms` records what a client writes for a query string, a form body, a cookie, a range and its default fields. DATA payloads are written whole. The capture server answers each request with `test/captures/tool/forms.html`. The files are not in `capture.rb all`; the boundaries of the multipart bodies change by run, and `test/test_form_captures.rb` asserts the parsed values.

| File | Client | Path to the capture server |
|---|---|---|
| `curl-forms.txt` | curl 8.7.1 | HTTP/2 direct |
| `chrome-forms.txt` | Chrome 158 headless, running `forms.html` | HTTP/1.1 to HAProxy |
| `node-forms.txt` | Node 26.14.0 fetch (`clients/forms.mjs`) | HTTP/1.1 to HAProxy |
| `python-forms.txt` | Python 3.15 urllib (`clients/forms.py`) | HTTP/1.1 to HAProxy |
| `ruby-forms.txt` | Ruby net/http (`clients/forms.rb`) | HTTP/1.1 to HAProxy |

Not recorded on this machine: Python requests and httpx (`clients/forms.py` uses the two when they are installed), Java (`clients/Forms.java`; no JDK is installed), Go and .NET.

`safari-forms.txt` and `firefox-forms.txt` were recorded on 2026-12-04 with the steps below, without a person at the browser: Safari 27.2 was opened with `open -g -a Safari http://127.0.0.1:47381/` (the regular profile, which had no cookies for the address), and Firefox 161.0.1 ran as `firefox --headless --no-remote --profile <new directory>`. The script got the browser name on its standard input 35 to 40 seconds later.

A browser that a person drives:

1. Run `ruby test/captures/tool/capture.rb firefox forms` (or `safari forms`, or `browser forms` for another browser). The script starts HAProxy on 127.0.0.1:47381 and prints the URL.
2. Open `http://127.0.0.1:47381/` in the browser. The page sets six cookies, submits three forms into hidden frames, sends the fetch and XMLHttpRequest requests, and adds a `video` and an image. Wait until the page says "done".
3. In the terminal, type the browser name and version and press Enter. The script writes `test/captures/data/firefox-forms.txt`.

The page runs its requests in the top window alone, because each response is the same page. A second visit sends the cookies of the first visit on the page request; a private window gives a clean run.

Findings (the parser results are in `test/test_form_captures.rb` and in the Captures section of each `docs/policy/*.md` file):

- A `%` with no two hex digits after it arrives as written from Chrome fetch, Node fetch and curl. curl sends the raw UTF-8 bytes of a non-ASCII character in a URL.
- Chrome, Node, Python and Ruby encode a form as `q=caf%C3%A9+au+lait&tags%5B%5D=a%26b&pct=100%25`. curl `--data-urlencode` leaves `[` and `]` raw and writes lowercase hex in a GET target.
- Chrome sends a cookie with no name as the value alone, a quoted value with its quotes, an empty value as `empty=`, and a non-ASCII value as UTF-8.
- Chrome, curl and Node write a quote in a multipart file name as `%22` and leave a backslash. Ruby net/http writes `\"` and `\\`, which `Tana::FieldValue::ContentDisposition` refuses.
- Safari and Firefox encode the query strings, the urlencoded bodies, the content types and the multipart file name as Chrome does. The multipart boundary of Safari is `----WebKitFormBoundary` and 16 characters, and that of Firefox is `----geckoformboundary` and 32 hex digits.
- The cookie that the page sets as `nameless-value` with no `=`: Chrome sends `nameless-value`, Firefox sends `nameless-value=`, and Safari sends no piece for it. Safari orders the cookies by name.
- Safari also requests `/apple-touch-icon.png`, `/apple-touch-icon-precomposed.png` and `/favicon.ico` twice.
- Chrome and Firefox send `bytes=0-` for a `video` element; Safari sends `bytes=0-1` and then `bytes=0-1445`. curl sends `bytes=0-0,-1` for `-r 0-0,-1`.
- curl `-d` and Python urllib label a body that the caller gave as `application/x-www-form-urlencoded`. Ruby net/http sends a String body with no `content-type`.

## Caddy

Caddy 2.11.9 (`caddy-plain.txt`, `caddy-repeat.txt`, recorded on 2026-12-03 with `ruby test/captures/tool/capture.rb caddy plain` and `caddy repeat`; not in `capture.rb all`). The config is `reverse_proxy h2c://127.0.0.1:47380` with `servers { protocols h1 h2c }`, `admin off` and `auto_https off`, and Caddy runs in the foreground with its data, config and home directories under `tmp/captures/caddy/`. For a UNIX socket the upstream is `reverse_proxy unix//path/to/tana.sock` with `transport http { versions h2c }` (`test/integration/test_server_proxies.rb`).

- SETTINGS to the backend: `ENABLE_PUSH=0 INITIAL_WINDOW_SIZE=4194304 MAX_FRAME_SIZE=1048576 MAX_HEADER_LIST_SIZE=10485760`. SETTINGS to an HTTP/2 client: `MAX_FRAME_SIZE=1048576 MAX_CONCURRENT_STREAMS=250 MAX_HEADER_LIST_SIZE=16704 HEADER_TABLE_SIZE=4096 INITIAL_WINDOW_SIZE=1048576` and setting 9 with the value 1 (`SETTINGS_NO_RFC7540_PRIORITIES`). Caddy does not advertise `SETTINGS_ENABLE_CONNECT_PROTOCOL` to a client.
- Pseudo-fields: `:authority`, `:method`, `:path`, `:scheme` in that order, with `:scheme: http` and no `host` field, for HTTP/1.1 and HTTP/2 clients alike.
- Added fields: `x-forwarded-for` (the address of the client), `x-forwarded-proto`, `x-forwarded-host`, `via` (`1.1 Caddy` or `2.0 Caddy`) and `accept-encoding: gzip` when the client sent no `accept-encoding`. Caddy sends no `forwarded` field. The order of the fields after the pseudo-fields differs from request to request.
- `x-forwarded-for` from the client is replaced: the two client values `192.0.2.1` and `198.51.100.2` arrive as the one value `127.0.0.1`. Tana behind Caddy uses `Tana::Server::Proxy::X_FORWARDED_FOR`.
- Two `accept` fields and two `content-type` fields arrive as two fields each. Two equal `content-length` values arrive as one. Two different `content-length` values, and two `host` fields from an HTTP/1.1 client with equal or different values, get a 400 from Caddy; an HTTP/2 client with two different `content-length` values gets RST_STREAM with PROTOCOL_ERROR.
- A field name with `_` from an HTTP/1.1 client is not forwarded. A value with leading and trailing spaces arrives without the spaces.
- The 10 requests of the plain scenario (5 from an HTTP/1.1 client, 5 from an HTTP/2 client) used one backend connection.
- WebSocket: Caddy does not turn an HTTP/1.1 upgrade into an extended CONNECT request for an h2c upstream. The handshake gets `502 Bad Gateway`, the Caddy log has `http2: invalid Upgrade request header: ["websocket"]`, and no frame of the request reaches the backend. An extended CONNECT request from an HTTP/2 client gets RST_STREAM with PROTOCOL_ERROR. No setting was found that changes this; the Caddy documentation was not read for one.

## Not covered

Chrome, Firefox and Safari speaking HTTP/2 directly need TLS with ALPN, which this capture server does not do. The Chrome capture went through HAProxy over HTTP/1.1.

HAProxy's `http-reuse` modes other than the default were not tried.

The nginx closing behavior was established by experiment on this machine and was not checked against the nginx source.
