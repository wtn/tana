FrameworkApp = lambda do |env|
  request = Rack::Request.new(env)
  raise "app error" if request.path_info == "/error"
  next [200, { "content-type" => "text/plain" }, Chunks.new] if request.path_info == "/stream"

  status = 200
  if (request.get? || request.head?) && (match = %r{\A/items/(\d+)\z}.match(request.path_info))
    result = [match[1], request.params["q"], env["HTTP_X_TOKEN"], request.cookies["theme"]]
  elsif request.post? && request.path_info == "/uploads"
    file = request.POST.fetch("file")
    io = file.fetch(:tempfile)
    status = 201
    result = [file[:filename], io.size, Digest::SHA256.hexdigest(io.read)]
  elsif request.post? && request.path_info == "/items"
    params = request.media_type == "application/json" ? JSON.parse(request.body.read) : request.POST
    title = params["title"]
    status = title ? 201 : 422
    result = [title.bytesize, title[0, 6]] if title
  else
    status = 404
  end
  [status, { "content-type" => "application/json" }, [JSON.generate(result)]]
end
