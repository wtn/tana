require "sinatra/base"

class FrameworkApp < Sinatra::Base
  get "/error" do
    raise "app error"
  end

  get "/stream" do
    content_type :text
    stream { |out| Chunks.new.each { |chunk| out << chunk } }
  end

  get "/items/:id" do
    content_type :json
    JSON.generate([params[:id], params[:q], env["HTTP_X_TOKEN"], request.cookies["theme"]])
  end

  post "/uploads" do
    content_type :json
    file = params.fetch("file")
    io = file.fetch(:tempfile)
    status 201
    JSON.generate([file[:filename], io.size, Digest::SHA256.hexdigest(io.read)])
  end

  post "/items" do
    content_type :json
    title = request.media_type == "application/json" ? JSON.parse(request.body.read)["title"] : params[:title]
    halt 422 unless title

    status 201
    JSON.generate([title.bytesize, title[0, 6]])
  end
end
