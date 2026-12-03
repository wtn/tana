<picture>
  <source media="(prefers-color-scheme: dark)" srcset="logo/dark.svg">
  <img src="logo/light.svg" width="100%" alt="Tana 棚, a black cat sleeping on a bookcase">
</picture>

# Tana

Web application server for Ruby and Spinel.

Provides an optimized HTTP engine with adapters for Rack 3, Rails, and Action Cable.

* **Parsing:** Single-pass, regex-free byte scanners over flat buffers. Low allocations on CRuby, unboxed loops on Spinel.
* **Concurrency:** Multi-process, thread-pool, and fiber reactor (with optional [io-event](https://github.com/socketry/io-event)). Run `tana tune` to optimize your configuration.
* **Protocols:** HTTP/2, HTTP/1.1, WebSockets, Server-Sent Events, PROXY protocol v2, and direct TLS 1.3 with live certificate reload.
* **Operations:** Zero-downtime restarts, worker recycling, graceful drain, asset serving with caching, health checks, metrics, and systemd integration.

## Usage

Requires CRuby 4.0+ or Spinel.

Serve a Rack app over HTTP/1.1:

```sh
tana serve config.ru --h1 --port 9292
```

Start a Rails app with Tana:

```sh
rails server -u tana
```

Set defaults in a Rails initializer such as `config/initializers/tana.rb`:

```ruby
Tana.configure do |config|
  config.mode = :reactor
  config.workers = 4
end
```

See the [guide](docs/index.md) for more details.

## Acknowledgements

Thanks to the Spinel team: [Matz](https://github.com/matz) and [HASUMI Hitoshi](https://github.com/hasumikin).

[Samuel Williams](https://github.com/ioquatix), [Jeremy Evans](https://github.com/jeremyevans), and [Nate Berkopec](https://github.com/nateberkopec) inspired this project.

The project logo uses [qiji-font](https://github.com/LingDong-/qiji-font) by Lingdong Huang.

## Contributing

Bug reports and pull requests are welcome on GitHub at https://github.com/wtn/tana.

## License

The gem is available as open source under the terms of the [MIT License](https://opensource.org/licenses/MIT).
