# A native Tana app: `tana serve examples/app.rb --port 9292`.
# The file sets Tana.app to an object with call(request, response) and
# may change Tana.config.

class Hello
  def call(request, response)
    if request.path == "/"
      response["content-type"] = "text/plain; charset=utf-8"
      response.deliver("hello from #{request.authority}\n")
    else
      response.status = 404
      response.deliver("not found\n")
    end
  end
end

Tana.app = Hello.new
Tana.config.max_threads = 8
