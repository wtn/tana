require "grape"

class FrameworkApp < Grape::API
  format :json

  rescue_from Grape::Exceptions::ValidationErrors do |error|
    error!({ error: error.message }, 422)
  end

  get "error" do
    raise "app error"
  end

  get "stream" do
    content_type "text/plain"
    stream Chunks.new
  end

  get "items/:id" do
    [params[:id], params[:q], env["HTTP_X_TOKEN"], cookies[:theme]]
  end

  params do
    requires :file, type: File
  end
  post "uploads" do
    file = params[:file]
    io = file.fetch(:tempfile)
    [file[:filename], io.size, Digest::SHA256.hexdigest(io.read)]
  end

  params do
    requires :title, type: String
  end
  post "items" do
    title = params[:title]
    [title.bytesize, title[0, 6]]
  end
end
