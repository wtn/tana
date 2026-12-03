require "hanami"
require "hanami/action"
require "hanami/routes"

module Shop
  class App < Hanami::App
    config.root = __dir__
  end

  class Show < Hanami::Action
    def handle(request, response)
      response.format = :json
      response.body = JSON.generate([request.params[:id], request.params[:q], request.env["HTTP_X_TOKEN"], request.cookies["theme"]])
    end
  end

  class Create < Hanami::Action
    def handle(request, response)
      title = request.media_type == "application/json" ? JSON.parse(request.body.read)["title"] : request.params[:title]
      halt 422 unless title

      response.format = :json
      response.status = 201
      response.body = JSON.generate([title.bytesize, title[0, 6]])
    end
  end

  class Upload < Hanami::Action
    def handle(request, response)
      file = request.params[:file]
      io = file.fetch(:tempfile)
      response.format = :json
      response.status = 201
      response.body = JSON.generate([file[:filename], io.size, Digest::SHA256.hexdigest(io.read)])
    end
  end

  class Routes < Hanami::Routes
    get "/error", to: ->(_env) { raise "app error" }
    get "/stream", to: ->(_env) { [200, { "content-type" => "text/plain" }, Chunks.new] }
    post "/uploads", to: ->(env) { Upload.new.call(env) }
    get "/items/:id", to: ->(env) { Show.new.call(env) }
    post "/items", to: ->(env) { Create.new.call(env) }
  end
end

Shop::App.boot
FrameworkApp = Shop::App
