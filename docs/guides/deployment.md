# Deployment

Tana can run behind a reverse proxy (HAProxy, nginx, or Caddy) or serve TLS 1.3 directly on public TCP ports. It also includes optional static file serving, `X-Sendfile` delivery, in-memory asset caching, and dynamic gzip compression.

## Behind a reverse proxy

```sh
tana serve config.ru --unix /run/tana/tana.sock --control-unix /run/tana/control.sock --trust-proxy unix --proxy-header forwarded --proxy-scheme --proxy-host
```

`--trust-proxy` specifies which immediate peers may supply client forwarding headers. Requests from untrusted peers keep their socket address, the listener scheme, and their own `Host` header. Repeat `--trust-proxy` to allow multiple sources:

* IPv4 or IPv6 addresses and CIDR prefixes (`127.0.0.1`, `10.0.0.0/8`, `::1`, `2001:db8::/32`).
* `unix` for peers connecting over UNIX socket listeners.
* `tls` for peers authenticated via `--tls-client-ca` or `--tls-client-cert`.

`--proxy-header` is required with `--trust-proxy` and selects the forwarding header family. Trusting the forwarded scheme and host requires explicit opt-in flags:

| `--proxy-header` | Client address | With `--proxy-scheme` | With `--proxy-host` |
|---|---|---|---|
| `forwarded` | `for` in `Forwarded` | `proto` in `Forwarded` | `host` in `Forwarded` |
| `x-forwarded-for` | `X-Forwarded-For` | `X-Forwarded-Proto` | `X-Forwarded-Host` |

Tana resolves the client address as the rightmost entry outside the trusted networks, so the proxy must append or overwrite the client address on every request. Only enable `--proxy-scheme` and `--proxy-host` when the proxy sets those fields unconditionally. In Ruby configuration, `Tana::Server::Proxy.new` accepts matching `scheme: true` and `host: true` options. Rack applications receive the resolved values in `REMOTE_ADDR`, `rack.url_scheme`, and `HTTP_HOST`, while raw `Client-IP`, `Forwarded`, and `X-Forwarded-*` headers are omitted from the Rack environment.

See [Forwarded and X-Forwarded-For policy](../policy/forwarded.md) for exact parsing rules.

### Proxy examples

Tested proxy configurations live under `examples/`:

* [examples/haproxy.cfg](../../examples/haproxy.cfg) connects over HTTP/2 on a UNIX socket with `http-reuse always` (sharing backend connections across WebSockets), sends `Forwarded` (`option forwarded proto host for`), runs HTTP/2 health checks on `/up`, and sets `timeout tunnel 60s` above Tana's 30-second `tunnel_idle_timeout`.
* [examples/nginx.conf](../../examples/nginx.conf) proxies HTTP/2 (`proxy_http_version 2`) and uses a `map` block to quote bracketed IPv6 addresses (`for="[::1]"`), as required by RFC 7239. Because nginx 1.31 does not proxy WebSockets over HTTP/2 upstreams, it routes `/cable` to a separate HTTP/1.1 upstream on the same socket (start Tana with `--h1-websocket`, `--h1 --h2c`, or `--reactor`).
* [examples/Caddyfile](../../examples/Caddyfile) proxies cleartext HTTP/2 (`versions h2c`) and routes `/cable` over HTTP/1.1 on the same socket. Because Caddy sends `X-Forwarded-For`, start Tana with `--proxy-header x-forwarded-for`.

Tana creates UNIX data and control sockets with mode `0600`. Grant the reverse proxy access only to the data socket (via `--unix-mode` or systemd socket activation), and keep the control socket restricted to operators.

## Direct TLS 1.3

Pass `--tls-cert` and `--tls-key` to enable TLS 1.3 on TCP listeners (UNIX sockets remain cleartext):

```sh
tana serve config.ru --port 443 --h1 --h2 --tls-cert chain.pem --tls-key key.pem --redirect-http 80
```

The certificate PEM file must contain the server certificate followed by any intermediate chain certificates. Adding `--redirect-http PORT` opens a plain HTTP listener on `PORT` that redirects requests to HTTPS.

### Mutual TLS (mTLS)

Require client certificates with `--tls-client-ca PEM` (verifying against a CA bundle) or `--tls-client-cert PEM` (pinning client public certificates, alone or alongside `--tls-client-ca`). Pairing mTLS with `--trust-proxy tls` trusts forwarding headers only from authenticated proxy peers.

### SNI (multiple certificates)

In Ruby configuration, `Tana::Server::TLS.sni(default_context, hosts)` maps exact lowercase hostnames (`"api.example.com"`) or single-label wildcards (`"*.example.com"`) to `OpenSSL::SSL::SSLContext` instances. All SNI contexts must share the default context's client verification policy, trust store, and pinned certificates. Use separate listeners when hosts require different client-certificate policies.

### PROXY protocol v2

Behind a Layer 4 load balancer that prepends a PROXY protocol v2 header before the TLS handshake, pass `--proxy-protocol` with `--trust-proxy` and `--proxy-header`. Tana verifies that the TCP peer matches a trusted network in `config.proxy` before reading the PROXY header, and bounds the header read and TLS handshake together under `preface_timeout`. On `--proxy-protocol` listeners, Tana ignores HTTP forwarding headers, including on PROXY v2 `LOCAL` connections. See [TLS policy](../policy/tls.md) for details.

## Static files, `X-Sendfile`, caching, and compression

Tana provides optional delivery layers that wrap both native and Rack applications:

* `--public DIR` (`config.public_dir`) serves regular files from `DIR` before calling the application, handling `ETag`, `Last-Modified`, conditional `GET`/`HEAD` (`304`), byte ranges (`206`/`416`), and precompressed sidecars (`.zst`, `.br`, `.gz`). Keep private files outside `DIR`. Paths containing dot-prefixed segments other than `.well-known` fall through to the application.
* `--public-prefix /assets/` (with `--public public`) restricts filesystem checks to decoded paths under `/assets/`, mapping `/assets/app.js` to `public/assets/app.js` while passing missing files to the application. When Tana or a proxy serves all static assets, disable framework static middleware (`config.public_file_server.enabled = false` in Rails or `set :static, false` in Sinatra) to avoid duplicate lookups.
* `--x-sendfile-root DIR` (`config.x_sendfile_root`) honors `X-Sendfile` headers from the application while confining resolved paths to `DIR`. Always authorize access in the application before setting `X-Sendfile`. Using `--x-sendfile` without a root allows serving any readable file on the host.
* `--asset-cache-mb MB` (`config.asset_cache_bytes`) enables a bounded in-memory LRU cache for `Cache-Control: public` responses, holding up to 32 `Vary` variants per key.
* `--compress` (`config.compress`) enables dynamic gzip compression for buffered responses of at least `config.compress_min_size` bytes (default 1,024) with compressible media types (`text/*`, JSON, JavaScript, XML, SVG, and WebAssembly). Responses with `Cache-Control: no-transform` or an existing `Content-Encoding` are skipped, `Vary: accept-encoding` is preserved, and strong ETags are converted to weak `W/` tags. Because compressed response sizes can leak secrets placed alongside user-controlled input (BREACH), send `Cache-Control: no-transform` on such pages or mask secrets per response as Rails does.

See [Deployment policy](../policy/deployment.md) for caching and variant rules.
