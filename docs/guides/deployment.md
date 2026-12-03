# Deployment

Tana can run behind a reverse proxy (HAProxy, nginx, or Caddy) or serve TLS 1.3 directly on public TCP ports. It also supports static file serving, `X-Sendfile`, in-memory asset caching, and dynamic gzip compression.

## Behind a reverse proxy

```sh
tana serve config.ru --unix /run/tana/tana.sock --control-unix /run/tana/control.sock --trust-proxy unix --proxy-header forwarded --proxy-scheme --proxy-host
```

`--trust-proxy` specifies which immediate peers are allowed to supply client forwarding headers. Requests from any other peer keep the peer's socket address, the listener's scheme, and their own `Host` header. Repeat `--trust-proxy` to trust multiple entries:

* IP addresses or CIDR prefixes (`127.0.0.1`, `10.0.0.0/8`, `::1`, `2001:db8::/32`).
* `unix` to trust peers connecting over UNIX socket listeners.
* `tls` to trust peers authenticated via `--tls-client-ca` or `--tls-client-cert`.

`--proxy-header` is required alongside `--trust-proxy` and selects the header family for the client IP address. Forwarding the scheme and host requires explicit opt-in flags:

| `--proxy-header` | Client address | With `--proxy-scheme` | With `--proxy-host` |
|---|---|---|---|
| `forwarded` | `for` in `Forwarded` | `proto` in `Forwarded` | `host` in `Forwarded` |
| `x-forwarded-for` | `X-Forwarded-For` | `X-Forwarded-Proto` | `X-Forwarded-Host` |

Tana selects the rightmost address outside the trusted networks, so configure your proxy to set or append the client address on every request. Enable `--proxy-scheme` and `--proxy-host` only when the proxy sets those headers on every request. In Ruby, `Tana::Server::Proxy.new` takes the equivalent `scheme: true` and `host: true` options. Rack apps receive the resolved values in `REMOTE_ADDR`, `rack.url_scheme`, and `HTTP_HOST`, and Tana omits raw `Client-IP`, `Forwarded` and `X-Forwarded-*` headers from the Rack environment.

See [Forwarded and X-Forwarded-For policy](../policy/forwarded.md) for exact parsing rules and malformed-header handling.

### Proxy examples

Working proxy configs are included under `examples/`:

* [examples/haproxy.cfg](../../examples/haproxy.cfg) connects to Tana over HTTP/2 on a UNIX socket, enables `http-reuse always` (which shares HTTP/2 connections across WebSockets and lowers memory per idle connection), sends `Forwarded` (`option forwarded proto host for`), configures HTTP/2 health checks on `/up`, and sets `timeout tunnel 60s` above Tana's default 30-second `tunnel_idle_timeout`.
* [examples/nginx.conf](../../examples/nginx.conf) proxies normal traffic over HTTP/2 (`proxy_http_version 2`) with a `map` block that formats IPv6 addresses in RFC 7239 bracketed-quoted form (`for="[::1]"`). Because nginx 1.31 does not relay WebSockets over HTTP/2 upstreams, the example routes `/cable` to a separate HTTP/1.1 upstream pointing at the same Tana socket (start Tana with `--h1-websocket`, `--h1 --h2c`, or `--reactor`).
* [examples/Caddyfile](../../examples/Caddyfile) proxies normal traffic over cleartext HTTP/2 (`versions h2c`) and routes `/cable` over HTTP/1.1 on the same socket. Because Caddy sends `X-Forwarded-For`, start Tana with `--proxy-header x-forwarded-for`.

UNIX listeners and control sockets are created with mode `0600`. Grant the proxy access only to the application listener. If the reverse proxy runs as a different OS user, grant explicit group/user access or use systemd socket activation (which preserves the permissions set by the service manager).

## Direct TLS 1.3

Pass `--tls-cert` and `--tls-key` to enable TLS 1.3 on TCP listeners (UNIX sockets stay cleartext):

```sh
tana serve config.ru --port 443 --h1 --h2 --tls-cert chain.pem --tls-key key.pem --redirect-http 80
```

The certificate file contains the server certificate followed by any intermediate chain certificates in PEM format. Passing `--redirect-http PORT` starts an HTTP listener on `PORT` that redirects plain HTTP requests to HTTPS.

### Mutual TLS (mTLS)

Require client certificates by adding `--tls-client-ca PEM` (to verify against one or more CA certificates) or `--tls-client-cert PEM` (to pin one or more client public certificates, alone or alongside `--tls-client-ca`). Combining mTLS with `--trust-proxy tls` trusts forwarding headers from authenticated proxy peers only.

### SNI (multiple certificates)

In Ruby, `Tana::Server::TLS.sni(default_context, hosts)` maps exact lowercase hostnames (`"api.example.com"`) or single-label wildcards (`"*.example.com"`) to `OpenSSL::SSL::SSLContext` instances. All SNI contexts must share the default context's client verification settings, trust store, and pinned certificates. Use separate listeners when different hosts need different client-certificate policies.

### PROXY protocol v2

When running behind a Layer 4 load balancer that prepends a PROXY protocol v2 header before the TLS handshake, pass `--proxy-protocol` alongside `--trust-proxy` and `--proxy-header`. The immediate TCP peer must match a trusted network in `config.proxy` before Tana reads the PROXY header, and the header read shares `preface_timeout` with the TLS handshake. On these listeners Tana ignores HTTP forwarding headers, including for PROXY v2 LOCAL connections. See [TLS policy](../policy/tls.md) for rule ids (`PROXY-V2`, `PROXY-V2-TIMEOUT`).

## Static files, `X-Sendfile`, caching, and compression

Tana includes optional server-layer delivery helpers that wrap both native and Rack apps:

* `--public DIR` (`config.public_dir`) serves regular files directly from `DIR` before calling the application, handling `ETag`, `Last-Modified`, conditional `GET`/`HEAD` (304), byte ranges (206/416), and precompressed sidecars (`.zst`, `.br`, `.gz`). Keep private files outside `DIR`. Any path component starting with `.` except `.well-known` falls through to the application.
* Use `--public public --public-prefix /assets/` to serve `/assets/app.js` from `public/assets/app.js`. Tana skips filesystem checks for decoded paths outside `/assets/`. Missing assets still reach the app. If Tana or a proxy serves everything the framework would serve, disable duplicate checks with `config.public_file_server.enabled = false` in Rails or `set :static, false` in Sinatra.
* `--x-sendfile-root DIR` (`config.x_sendfile_root`) enables `X-Sendfile` responses from the application while restricting resolved paths to `DIR`. Perform authorization checks in the app before setting the header. Using `--x-sendfile` without a root allows serving any readable file on the filesystem.
* `--asset-cache-mb MB` (`config.asset_cache_bytes`) enables a bounded in-memory LRU cache for responses carrying `Cache-Control: public`, storing up to 32 `Vary` variants per cache key within the byte budget.
* `--compress` (`config.compress`) enables on-the-fly gzip compression for buffered dynamic responses of at least `config.compress_min_size` bytes (default 1024) with compressible media types (`text/*`, JSON, JavaScript, XML, SVG, WebAssembly). Responses carrying `Cache-Control: no-transform` or an existing `Content-Encoding` are left untouched, `Vary: accept-encoding` is preserved, and strong ETags are weakened to `W/` when compressed. The length of a compressed response leaks its content when a page holds a secret (a CSRF token, for example) next to text from the request (the BREACH attack). Send `Cache-Control: no-transform` with such pages, or mask the secret for each response as Rails does.

See [Deployment policy](../policy/deployment.md) for caching and variant rules (`DEPLOY-ASSET`, `DEPLOY-VARIANT`, `DEPLOY-PUBLIC`, `DEPLOY-SENDFILE`).
