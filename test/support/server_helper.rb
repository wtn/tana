require "test_helper"
require "tmpdir"
require "tana/server"
require "tana/server/uploads"
require "tana/websocket/deflate"
require "tana/client"

# A Tana::Server on a UNIX socket in a temporary directory, and clients
# for it.
module ServerTest
  include TanaTest

  Frame = Tana::HTTP2::Frame

  # A page that opens a WebSocket with compression to /cable, checks
  # the echo of a short and of a long text and of a binary message,
  # closes, and reports to /ws-report.
  WS_PAGE = <<~HTML.freeze
    <!doctype html>
    <meta charset="utf-8">
    <title>Tana WebSocket test</title>
    <script>
    const socket = new WebSocket("ws://" + location.host + "/cable?deflate", ["chat"]);
    socket.binaryType = "arraybuffer";
    const long = "caf\\u00e9 au lait ".repeat(10000);
    const seen = [];
    const report = (result) => fetch("/ws-report?result=" + encodeURIComponent(result));
    socket.onopen = () => {
      seen.push("open " + socket.protocol + " " + socket.extensions);
      socket.send("hi");
      socket.send(long);
      socket.send(new Uint8Array([0, 255, 254]).buffer);
    };
    socket.onmessage = (event) => {
      if (typeof event.data === "string") {
        seen.push(event.data === "echo " + long ? "long" : event.data);
      } else {
        seen.push("binary " + Array.from(new Uint8Array(event.data)).join(","));
        socket.close(1000, "done");
      }
    };
    socket.onclose = (event) => report(seen.join("|") + "|closed " + event.code + " " + event.wasClean);
    socket.onerror = () => seen.push("error");
    </script>
  HTML

  # The app of the server tests, by path.
  class App
    attr_reader :seen

    def initialize
      @seen = Queue.new
      @hold = Queue.new
    end

    def release
      @hold << true
    end

    def call(request, response)
      case request.path
      when "/"
        response["content-type"] = "text/plain"
        response.deliver("hello")
      when "/form"
        form = request.form
        line = Array.new(form.count) { |i| "#{form.name(i)}=#{form.value(i)}" }.join("|")
        response["x-q"] = request.query_params["q"].to_s
        response["x-sid"] = request.cookies["sid"].to_s
        response.deliver(line)
      when "/upload", "/upload-raise"
        uploads = Tana::Server::Uploads.new
        request.form(uploads)
        @seen << uploads.file(0).path
        raise "after the upload" if request.path == "/upload-raise"

        response.deliver("#{uploads.filename(0)} #{uploads.size(0)} #{uploads.file(0).read}")
      when "/feed"
        # Messages of 10 KB with enqueue, which does not wait for
        # the client, then the messages of the client until the end.
        count = (request.query_params["count"] || "50").to_i
        socket = response.accept_websocket(request)
        count.times { |i| break unless socket.enqueue("#{i} #{"x" * 10_000}") }
        while socket.read
        end
        @seen << "#{socket.close_code} #{socket.error}"
      when "/ws-page"
        response["content-type"] = "text/html; charset=utf-8"
        response.deliver(WS_PAGE)
      when "/ws-report"
        @seen << "report #{request.query_params["result"]}"
        response.deliver("ok")
      when "/cable"
        deflate = request.query == "deflate" ? Tana::WebSocket::Deflate.negotiate(request["sec-websocket-extensions"]) : nil
        socket = response.accept_websocket(request, request.websocket_protocols.first, 1_048_576, deflate)
        if request.query == "idle"
          socket.idle_timeout = 0.1
          socket.pong_timeout = 0.1
        end
        socket.close_timeout = 0.1 if request.query == "close"
        @seen << Thread.current.name.to_s
        while (message = socket.read)
          break if message == "leave"
          raise "in the tunnel" if message == "raise"

          if socket.text?
            socket.write("echo #{message}")
          else
            socket.write_binary(message)
          end
        end
        @seen << "#{socket.close_code} #{socket.error}"
      when "/form-late"
        response.write("started")
        request.form
        response.finish
      when "/echo"
        body = request.body.read_all
        response["x-length"] = request.body.length.to_s
        response["x-address"] = request.remote_address.to_s
        trailers = request.trailers
        response["x-trailer"] = trailers["x-checksum"].to_s if trailers
        response.deliver(body)
      when "/count"
        total = 0
        chunks = 0
        request.body.each do |chunk|
          total += chunk.bytesize
          chunks += 1
        end
        response.deliver("#{total} #{request.body.length}")
      when "/big"
        size = request.query.to_i
        response["content-length"] = size.to_s
        written = 0
        while written < size
          piece = [size - written, 50_000].min
          response.write("x" * piece)
          written += piece
        end
        response.finish
      when "/stream"
        3.times { |i| response.write("chunk #{i}\n") }
        response.trailers.add("x-checksum", "abc")
        response.finish
      when "/hold"
        @seen << request.path
        @hold.pop
        response.status = 204
        response.finish
      when "/raise"
        raise "app failure"
      when "/raise-late"
        response.write("partial")
        raise "app failure after the head"
      when "/thread"
        thread = Thread.current
        response.deliver("#{thread.name} #{thread.thread_variable_get(:tana_role)} #{thread.priority}")
      when "/no-finish"
        response.status = 202
      when "/no-read"
        response.deliver("early")
      when "/cancelled"
        @seen << "started"
        begin
          loop do
            response.write("x" * 1000)
            sleep 0.005
          end
        rescue Tana::Error => e
          @seen << e.rule
          raise
        end
      end
    end
  end

  # tcp adds a TCP listener beside the UNIX socket, on 127.0.0.1 or
  # on the address given, with its port in @tcp_port. websocket makes
  # the listeners take a WebSocket upgrade over HTTP/1.1.
  def start_server(app = App.new, tcp: false, websocket: false)
    @app = app
    @errors = Queue.new
    @dir = Dir.mktmpdir("tana-server")
    @path = File.join(@dir, "tana.sock")
    config = Tana::Server::Config.new
    errors = @errors
    config.error_handler = ->(error, context) { errors << "#{context}: #{error.message}" }
    yield config if block_given?
    @server = Tana::Server.new(app, config)
    @server.listen_unix(@path)
    @tcp_port = @server.listen_tcp(tcp == true ? "127.0.0.1" : tcp, 0) if tcp
    if websocket
      require "tana/server/upgrade"
      Tana::Server::Upgrade.enable(@server)
    end
    @server.start
    @clients = []
    @server
  end

  def client
    one = Tana::Client.unix(@path, timeout: 5.0)
    one.start
    @clients << one
    one
  end

  def teardown
    @clients&.each do |one|
      one.close
    rescue IOError
      nil
    end
    @server&.stop(1.0)
    FileUtils.remove_entry(@dir) if @dir
  end
end
