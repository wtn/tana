require "action_controller/railtie"

class FrameworkApp < Rails::Application
  config.root = __dir__
  config.load_defaults 8.0
  config.eager_load = false
  config.secret_key_base = "tana-test-" * 8
  config.logger = Logger.new(nil)
  config.action_dispatch.show_exceptions = :all
end

class MetalController < ActionController::Metal
  def show
    self.content_type = "text/plain"
    self.response_body = "metal #{params[:id]} #{request.headers["X-Token"]}"
  end
end

class LiveController < ActionController::Base
  include ActionController::Live

  def events
    response.headers["Content-Type"] = "text/event-stream"
    response.stream.write("data: first\n\n")
    response.stream.write("data: last\n\n")
  ensure
    response.stream.close
  end
end

class ItemsController < ActionController::API
  def error
    raise "app error"
  end

  def stream
    self.content_type = "text/plain"
    self.response_body = Chunks.new
  end

  def show
    render json: [params[:id], params[:q], request.headers["X-Token"], request.cookies["theme"]]
  end

  def upload
    file = params.require(:file)
    render json: [file.original_filename, file.size, Digest::SHA256.hexdigest(file.read)], status: 201
  end

  def create
    title = params[:title]
    return head 422 unless title

    render json: [title.bytesize, title[0, 6]], status: 201
  end
end

FrameworkApp.initialize!
FrameworkApp.routes.draw do
  get "/metal/:id", to: "metal#show"
  get "/live", to: "live#events"
  get "/error", to: "items#error"
  get "/stream", to: "items#stream"
  post "/uploads", to: "items#upload"
  resources :items, only: [:show, :create]
end
