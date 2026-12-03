require "tana/sse"
require "tana/server/uploads"

class SoakApp
  def call(request, response)
    case request.path
    when "/" then response.deliver("ok")
    when "/big" then response.deliver("x" * 1_048_576)
    when "/slow"
      sleep 0.25
      response.deliver("slow")
    when "/upload"
      files = Tana::Server::Uploads.new
      request.form(files)
      total = 0
      files.count.times { |i| total += files.size(i) }
      response.deliver(total.to_s)
    when "/sse"
      sse = Tana::SSE.new(response)
      20.times do |i|
        sse.event("tick #{i}", id: i.to_s)
        sleep 0.02
      end
      sse.close
    else
      if request.websocket?
        echo(response.accept_websocket(request))
      else
        response.status = 404
        response.deliver("")
      end
    end
  end

  # A drain sends a Close frame, after which a write raises.
  def echo(socket)
    while (message = socket.read)
      socket.write(message)
    end
  rescue Tana::Error
    nil
  end

  def self.configure(config)
    config.goaway_delay = 0.2
    config.drain_timeout = 3.0
    config.max_threads = 16
    config.max_queue = 16
    config.queue_timeout = 1.0
  end
end
