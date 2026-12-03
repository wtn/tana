# A Rails app in one file, for test/integration/test_rails.rb: run through
# `tana serve test/integration/rails/config.ru`, outside the bundle of Tana, with
# the rails gem that is installed.

require "action_controller/railtie"
require "logger"

class TanaRailsApp < Rails::Application
  config.root = __dir__
  config.load_defaults Rails::VERSION::STRING.to_f
  config.eager_load = false
  config.secret_key_base = "tana-test-" * 8
  config.hosts.clear
  config.logger = Logger.new(nil)
  config.consider_all_requests_local = false
  config.action_dispatch.show_exceptions = :all
  config.session_store :cookie_store, key: "_tana_session"
  config.action_dispatch.cookies_same_site_protection = :lax
  # The test posts forms with no authenticity token.
  config.action_controller.default_protect_from_forgery = false
  config.action_controller.allow_forgery_protection = false
  # The proxy on the UNIX socket is trusted for X-Forwarded-For.
  config.action_dispatch.trusted_proxies = [IPAddr.new("127.0.0.1"), IPAddr.new("::1")]
end

class PagesController < ActionController::Base
  include ActionController::Live

  def show
    render plain: "hello #{params[:name]} q=#{params[:q]} scheme=#{request.scheme} ssl=#{request.ssl?} host=#{request.host} " \
                  "port=#{request.port} ip=#{request.remote_ip} method=#{request.request_method} protocol=#{request.env["SERVER_PROTOCOL"]}"
  end

  def create
    upload = params[:upload]
    render json: {
      title: params[:title], tags: params[:tags], user: params.dig(:user, :name),
      upload: upload && { name: upload.original_filename, type: upload.content_type, size: upload.size, head: upload.read(9) },
      length: request.content_length, media: request.media_type,
    }
  end

  def json
    render json: { echo: params.require(:page).permit(:title).to_h, raw: request.raw_post.bytesize }
  end

  def counter
    session[:count] = session[:count].to_i + 1
    cookies[:plain] = { value: "café", path: "/" }
    render plain: "count #{session[:count]} cookie #{cookies[:plain]}"
  end

  def stream
    response.headers["content-type"] = "text/plain"
    3.times { |i| response.stream.write("chunk #{i}\n") }
  ensure
    response.stream.close
  end

  def file
    send_file __FILE__, type: "text/plain", disposition: "inline"
  end

  def boom
    raise "rails app failure"
  end

  def moved
    redirect_to "/pages/there"
  end

  def empty
    head :no_content
  end
end

TanaRailsApp.initialize!
TanaRailsApp.routes.draw do
  get "/pages/:name", to: "pages#show"
  post "/pages", to: "pages#create"
  post "/json", to: "pages#json"
  get "/counter", to: "pages#counter"
  get "/stream", to: "pages#stream"
  get "/file", to: "pages#file"
  get "/boom", to: "pages#boom"
  get "/moved", to: "pages#moved"
  get "/empty", to: "pages#empty"
end

run TanaRailsApp
