<picture>
  <source media="(prefers-color-scheme: dark)" srcset="logo/dark.svg">
  <img src="logo/light.svg" width="100%" alt="Tana 棚, a black cat sleeping on a bookcase">
</picture>

Web application server for Ruby and Spinel.

## Motivation and Design

The Rack + Puma architecture is outmoded, but cannot be overhauled due to backwards compatibility and stakeholder consensus requirements. So we break the logjam by removing them from the stack, while providing a compatibility layer for Rack 3 protocol.

### Parsing

Protocol and header parsers are single-pass, linear-time byte scanners. They enforce explicit size bounds and use no regular expressions, eliminating ReDoS and parser ambiguity.

Request data is stored as flat integer spans over packed buffers. On CRuby, this keeps per-request allocations low. Under Spinel, the same code compiles to unboxed loops.

### Concurrency

Thread-pool, fiber reactor, and multi-process concurrency are provided to accommodate different use-case scenarios. The fiber reactor optionally supports [io-event](https://github.com/socketry/io-event) for long-lived or high-concurrency connections.

### Performance

Run `tana tune` against your app to benchmark options and find a recommended configuration.

## Features

* Reverse proxy support using HTTP/2, HTTP/1.1, and PROXY protocol v2
* Multi-process, thread-pool, and fiber concurrency
* WebSockets and Server-Sent Events
* Zero-downtime restarts, worker recycling, and graceful drain
* Health checks, metrics, and systemd integration
* Built-in asset serving with caching
* Direct TLS 1.3 serving with live certificate reload
* Adapters for Rack 3, Rails, and Action Cable

## Usage

Requires CRuby 4.0+ or Spinel.

Serve a native app or Rack `config.ru`:

```sh
tana serve examples/app.rb --http1 --port 9292
tana serve config.ru --reactor --workers 4 --port 9292
tana tune config.ru --path /
rails server -u tana
```

Optionally configure defaults in `config/tana.rb` or a Rails initializer:

```ruby
Tana.configure do |config|
  config.mode = :reactor
  config.workers = 4
end
```

## Acknowledgements

Thanks to [Samuel Williams](https://github.com/ioquatix), [Jeremy Evans](https://github.com/jeremyevans), and [Nate Berkopec](https://github.com/nateberkopec) for inspiring this project.

The logo uses [qiji-font](https://github.com/LingDong-/qiji-font) by Lingdong Huang.

## Contributing

Bug reports and pull requests are welcome on GitHub at https://github.com/wtn/tana.

## License

The gem is available as open source under the terms of the [MIT License](https://opensource.org/licenses/MIT).
