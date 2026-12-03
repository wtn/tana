# A Rack app: `tana serve examples/config.ru --port 9292`. Needs the
# rack gem.

run lambda { |env|
  [200, { "content-type" => "text/plain; charset=utf-8" }, ["hello from #{env["HTTP_HOST"]}\n"]]
}
