# Records the HTTP/2 frames a client sends to a cleartext HTTP/2 server.
# Runs under CRuby:
#
#   ruby test/captures/tool/capture.rb <client> <scenario>
#   ruby test/captures/tool/capture.rb all
#
# Clients: curl, haproxy, nginx, caddy, chrome (headless, through HAProxy).
# caddy is not in `all`; it has the plain and repeat scenarios.
# Scenarios: plain, bare, table-size-0, resize, upload, cookies, repeat, parallel.
#
# The forms scenario records what a client writes for a query string, a
# form body, a cookie, a range and its default fields:
#
#   ruby test/captures/tool/capture.rb <curl|node|python|ruby|java|chrome> forms
#   ruby test/captures/tool/capture.rb <firefox|safari|browser> forms
#
# curl speaks HTTP/2 to the capture server. The other clients speak
# HTTP/1.1 to HAProxy. The server answers each request of the forms scenario
# with test/captures/tool/forms.html, whose script sends the requests of a
# browser. chrome runs headless. For firefox, safari and browser the script
# prints a URL to open by hand and writes the file when Enter is pressed.
# DATA payloads are written whole in the forms scenario. The client scripts
# are in test/captures/tool/clients/.
#
# The websocket scenario records a WebSocket of headless Chrome through
# HAProxy:
#
#   ruby test/captures/tool/capture.rb chrome websocket
#
# The server answers a GET with test/captures/tool/websocket.html and a request
# with no END_STREAM on its HEADERS frame (the extended CONNECT) with
# ":status 200" and no frame after it. DATA payloads are written whole.
#
# The server answers a request with ":status 200", "content-length: 2" and a
# DATA frame "ok". bare answers with a HEADERS frame that carries END_STREAM.
# table-size-0 advertises SETTINGS_HEADER_TABLE_SIZE 0 in the first SETTINGS.
# resize sends SETTINGS_HEADER_TABLE_SIZE 0 and then 4096 before the response
# to the first request of a connection. parallel delays each response 0.5 s.
#
# The output is test/captures/data/<client>-<scenario>.txt: "#" comment lines,
# a "# connection N" line before the frames of each connection, and one line
# per frame the client sent (9-byte header in hex, a space, payload in hex).
# A DATA payload over 64 bytes is written as "*<length>". A
# "# ack header_table_size N" line follows the SETTINGS ACK frame that
# acknowledged a SETTINGS_HEADER_TABLE_SIZE of ours.
#
# Proxy configs, the nginx prefix and upload payloads go to tmp/captures/.

require "socket"
require "timeout"
require "fileutils"

PREFACE = "PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n".b
DATA = 0x0
HEADERS = 0x1
RST_STREAM = 0x3
SETTINGS = 0x4
PING = 0x6
GOAWAY = 0x7
WINDOW_UPDATE = 0x8
CONTINUATION = 0x9
END_STREAM = 0x1
END_HEADERS = 0x4
ACK = 0x1
HEADER_TABLE_SIZE = 0x1
ENABLE_CONNECT_PROTOCOL = 0x8

CAPTURE_PORT = 47_380
HAPROXY_PORT = 47_381
NGINX_PORT = 47_382
CADDY_PORT = 47_383
HAPROXY = "/opt/homebrew/bin/haproxy"
NGINX = "/opt/homebrew/bin/nginx"
CADDY = "/opt/homebrew/opt/caddy/bin/caddy"
CHROME = "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome"
ROOT = File.expand_path("../../..", __dir__)
SCRATCH = "tmp/captures"
UPLOAD = "#{SCRATCH}/upload-1mib.bin"
BIG_COOKIE = "big=" + Random.new(1).then { |random|
  alphabet = [*"A".."Z", *"a".."z", *"0".."9", "-", "_"]
  Array.new(22_000) { alphabet[random.rand(64)] }.join
}
H1 = ["--http1.1"].freeze
H2 = ["--http2-prior-knowledge"].freeze
CLIENTS = %w[curl haproxy nginx caddy chrome].freeze
SCENARIOS = %w[plain bare table-size-0 resize upload cookies repeat parallel].freeze
FORMS = "forms"
FORMS_CLIENTS = %w[curl node python ruby java chrome firefox safari browser].freeze
FORMS_PAGE = File.binread(File.join(__dir__, "forms.html")).freeze
WEBSOCKET = "websocket"
WEBSOCKET_PAGE = File.binread(File.join(__dir__, "websocket.html")).freeze
FORMS_FILE = "résumé \"final\" \\ x.txt"

Label = Struct.new(:text, :connect)

def frame(type, flags, stream, payload)
  [payload.bytesize >> 8, payload.bytesize & 0xff, type, flags, stream].pack("nCCCN") + payload
end

def read_exact(socket, length)
  data = "".b
  while data.bytesize < length
    chunk = socket.read(length - data.bytesize)
    return nil if chunk.nil? || chunk.empty?

    data << chunk
  end
  data
end

class CaptureServer
  Connection = Struct.new(:id, :socket, :lines, :mutex, :thread, :requests, :pending)

  def initialize(port, scenario)
    @scenario = scenario
    @server = TCPServer.new("127.0.0.1", port)
    @connections = []
    @labels = []
    @lock = Mutex.new
    @accept = Thread.new { accept_loop }
  end

  def expect(labels)
    @lock.synchronize { @labels.concat(labels) }
  end

  def unclaimed
    @lock.synchronize do
      left = @labels.dup
      @labels.clear
      left
    end
  end

  def stop
    @server.close
    @accept.join
    @connections.each do |connection|
      connection.thread.join(1)
      connection.socket.close unless connection.socket.closed?
      connection.thread.join
    end
    @connections
  end

  private

  def accept_loop
    loop do
      socket = @server.accept
      connection = Connection.new(@connections.size + 1, socket, [], Mutex.new, nil, 0, [])
      @connections << connection
      connection.thread = Thread.new { serve(connection) }
    end
  rescue IOError
    nil
  end

  def send_frame(connection, type, flags, stream, payload)
    connection.mutex.synchronize { connection.socket.write(frame(type, flags, stream, payload)) }
  rescue IOError, SystemCallError
    nil
  end

  def send_settings(connection, table_size)
    settings = "".b
    settings << [ENABLE_CONNECT_PROTOCOL, 1].pack("nN") if connection.pending.empty?
    settings << [HEADER_TABLE_SIZE, table_size].pack("nN") if table_size
    send_frame(connection, SETTINGS, 0, 0, settings)
    connection.pending << table_size
    connection.lines << "# sent SETTINGS header_table_size #{table_size}" if table_size
  end

  def frame_line(header, payload)
    return header.unpack1("H*") if payload.empty?
    if header.getbyte(3) == DATA && payload.bytesize > 64 && @scenario != FORMS && @scenario != WEBSOCKET
      return "#{header.unpack1("H*")} *#{payload.bytesize}"
    end

    "#{header.unpack1("H*")} #{payload.unpack1("H*")}"
  end

  def finish_request(connection, stream)
    connection.requests += 1
    if @scenario == "resize" && connection.requests == 1
      send_settings(connection, 0)
      send_settings(connection, 4096)
    end
    if @scenario == "parallel"
      Thread.new do
        sleep 0.5
        respond(connection, stream)
      end
    else
      respond(connection, stream)
    end
  end

  # nginx closes an upstream connection whose first response ends on the
  # HEADERS frame, so the response has a body except in the bare scenario.
  def respond(connection, stream)
    if @scenario == "bare"
      send_frame(connection, HEADERS, END_HEADERS | END_STREAM, stream, "\x88".b)
    elsif @scenario == FORMS || @scenario == WEBSOCKET
      page = @scenario == FORMS ? FORMS_PAGE : WEBSOCKET_PAGE
      block = "\x88".b + hpack_literal("content-type", "text/html; charset=utf-8") +
        hpack_literal("content-length", page.bytesize.to_s) + hpack_literal("cache-control", "no-store")
      send_frame(connection, HEADERS, END_HEADERS, stream, block)
      send_frame(connection, DATA, END_STREAM, stream, page)
    else
      send_frame(connection, HEADERS, END_HEADERS, stream, "\x88\x0f\x0d\x012".b)
      send_frame(connection, DATA, END_STREAM, stream, "ok")
    end
  end

  def serve(connection)
    socket = connection.socket
    lines = connection.lines
    unless read_exact(socket, PREFACE.bytesize) == PREFACE
      lines << "# refused: wrong client connection preface"
      return
    end

    send_settings(connection, @scenario == "table-size-0" ? 0 : nil)
    last_stream = 0
    tunnels = {}
    block_stream = 0
    block_end_stream = false
    while (header = read_exact(socket, 9))
      high, low, type, flags, stream = header.unpack("nCCCN")
      length = (high << 8) | low
      payload = length.zero? ? "".b : read_exact(socket, length)
      break unless payload

      stream &= 0x7fffffff
      if type == HEADERS && stream > last_stream
        last_stream = stream
        label = @lock.synchronize { @labels.shift }
        lines << "# request: #{label.text}" if label
        tunnels[stream] = true if label&.connect
      end
      lines << frame_line(header, payload)
      case type
      when SETTINGS
        if flags & ACK == 0
          send_frame(connection, SETTINGS, ACK, 0, "")
        else
          size = connection.pending.shift
          lines << "# ack header_table_size #{size}" if size
        end
      when PING
        send_frame(connection, PING, ACK, 0, payload) if flags & ACK == 0
      when HEADERS
        block_stream = stream
        block_end_stream = flags & END_STREAM != 0
        tunnels[stream] = true if @scenario == WEBSOCKET && !block_end_stream
      when DATA
        if length > 0
          send_frame(connection, WINDOW_UPDATE, 0, 0, [length].pack("N"))
          send_frame(connection, WINDOW_UPDATE, 0, stream, [length].pack("N")) if flags & END_STREAM == 0
        end
        if flags & END_STREAM != 0
          if tunnels.delete(stream)
            send_frame(connection, DATA, END_STREAM, stream, "")
          else
            finish_request(connection, stream)
          end
        end
      when RST_STREAM
        tunnels.delete(stream)
      end
      next unless (type == HEADERS || type == CONTINUATION) && flags & END_HEADERS != 0

      if tunnels[block_stream]
        send_frame(connection, HEADERS, END_HEADERS, block_stream, "\x88".b)
      elsif block_end_stream
        finish_request(connection, block_stream)
      end
    end
  rescue IOError, SystemCallError
    nil
  ensure
    socket.close unless socket.closed?
  end
end

def hpack_integer(value, prefix_bits, first)
  limit = (1 << prefix_bits) - 1
  return [first | value].pack("C") if value < limit

  out = [first | limit].pack("C")
  value -= limit
  while value >= 128
    out << [(value & 0x7f) | 0x80].pack("C")
    value >>= 7
  end
  out << [value].pack("C")
end

# Literal field without indexing, new name, no Huffman coding.
def hpack_literal(name, value)
  "\x00".b + hpack_integer(name.bytesize, 7, 0) + name.b + hpack_integer(value.bytesize, 7, 0) + value.b
end

def response_status(block)
  offset = 0
  offset += 1 while block.getbyte(offset) & 0xe0 == 0x20
  first = block.getbyte(offset)
  static = { 8 => "200", 9 => "204", 10 => "206", 11 => "304", 12 => "400", 13 => "404", 14 => "500" }
  return static.fetch(first & 0x7f, "header block #{block.unpack1("H*")}") if first & 0x80 != 0

  index = first & 0xc0 == 0x40 ? first & 0x3f : first & 0x0f
  return block.byteslice(offset + 2, 3) if index.between?(8, 14) && block.getbyte(offset + 1) == 3

  "header block #{block.unpack1("H*")}"
end

def raw_h2(port, fields, body)
  socket = TCPSocket.new("127.0.0.1", port)
  block = fields.map { |name, value| hpack_literal(name, value) }.join
  out = PREFACE + frame(SETTINGS, 0, 0, "") + frame(HEADERS, END_HEADERS | (body ? 0 : END_STREAM), 1, block)
  out << frame(DATA, END_STREAM, 1, body) if body
  socket.write(out)
  Timeout.timeout(3) do
    loop do
      header = read_exact(socket, 9) or return "connection closed with no response"
      high, low, type, flags, stream = header.unpack("nCCCN")
      payload = read_exact(socket, (high << 8) | low) or return "connection closed with no response"
      case type
      when SETTINGS
        socket.write(frame(SETTINGS, ACK, 0, "")) if flags & ACK == 0
      when HEADERS
        return "response :status #{response_status(payload)}" if stream == 1
      when RST_STREAM
        return "RST_STREAM error code #{payload.unpack1("N")}"
      when GOAWAY
        return "GOAWAY error code #{payload.unpack("NN")[1]}"
      end
    end
  end
rescue Timeout::Error
  "no response in 3 s"
rescue SystemCallError => error
  "socket error #{error.class}"
ensure
  socket&.close
end

def raw_h1(port, request, whole: true)
  socket = TCPSocket.new("127.0.0.1", port)
  socket.write(request)
  response = "".b
  begin
    Timeout.timeout(3) do
      response << socket.readpartial(65_536)
      loop { response << socket.readpartial(65_536) } if whole
    end
  rescue Timeout::Error, EOFError, SystemCallError
    nil
  end
  response.lines.first&.strip || "connection closed with no response"
ensure
  socket&.close
end

def version(command)
  IO.popen(command, err: [:child, :out], &:read).lines.first.strip
end

def wait_for_port(port)
  50.times do
    TCPSocket.new("127.0.0.1", port).close
    return
  rescue SystemCallError
    sleep 0.1
  end
  raise "nothing listens on port #{port}"
end

def stop_process(pid)
  Process.kill("TERM", pid)
  Process.wait(pid)
rescue Errno::ESRCH, Errno::ECHILD
  nil
end

def haproxy_config(big)
  <<~CFG
    global
      nbthread 1
    #{"  tune.bufsize 65536" if big}
    defaults
      mode http
      timeout connect 2s
      timeout client 30s
      timeout server 30s
      timeout tunnel 30s
    frontend fe
      bind 127.0.0.1:#{HAPROXY_PORT}
      default_backend be
    backend be
      option forwarded proto host for
      server app 127.0.0.1:#{CAPTURE_PORT} proto h2
  CFG
end

def nginx_config(big)
  <<~CFG
    daemon off;
    worker_processes 1;
    pid nginx.pid;
    error_log error.log notice;
    events {
      worker_connections 256;
    }
    http {
      access_log off;
      client_body_temp_path client_body;
      proxy_temp_path proxy;
      fastcgi_temp_path fastcgi;
      uwsgi_temp_path uwsgi;
      scgi_temp_path scgi;
      upstream capture {
        server 127.0.0.1:#{CAPTURE_PORT};
        keepalive 16;
      }
      server {
        listen 127.0.0.1:#{NGINX_PORT};
        http2 on;
        client_max_body_size 2m;
    #{"    large_client_header_buffers 4 64k;" if big}
        location / {
          proxy_pass http://capture;
          proxy_http_version 2;
          proxy_set_header Host $http_host;
          proxy_set_header Forwarded "for=$remote_addr;proto=$scheme;host=\\"$http_host\\"";
          proxy_buffering off;
          proxy_request_buffering off;
        }
        location /buffered/ {
          proxy_pass http://capture;
          proxy_http_version 2;
          proxy_set_header Host $http_host;
          proxy_request_buffering on;
        }
      }
    }
  CFG
end

class Run
  def initialize(client, scenario)
    @client = client
    @scenario = scenario
    @notes = []
    FileUtils.mkdir_p(File.join(ROOT, SCRATCH))
  end

  def call
    note(version(["curl", "--version"])) if %w[curl haproxy nginx caddy].include?(@client)
    note("Caddy #{version([CADDY, "version"])}") if @client == "caddy"
    note(version([HAPROXY, "-v"])) unless %w[curl nginx caddy].include?(@client)
    note(version([NGINX, "-v"])) if @client == "nginx"
    note(version([CHROME, "--version"])) if @client == "chrome"
    note("date: #{Time.now.strftime("%Y-%m-%d")}")
    note("scenario: #{@scenario}")
    @server = CaptureServer.new(CAPTURE_PORT, @scenario)
    begin
      send("#{@client}_run")
    ensure
      connections = @server.stop
    end
    write(connections)
  end

  private

  def note(line)
    @notes << line
  end

  def write(connections)
    path = File.join(__dir__, "../data", "#{@client}-#{@scenario}.txt")
    File.open(path, "w") do |file|
      @notes.each { |line| file.puts("# #{line}") }
      connections.each do |connection|
        file.puts("# connection #{connection.id}")
        connection.lines.each { |line| file.puts(line) }
      end
    end
    frames = connections.sum { |connection| connection.lines.count { |line| !line.start_with?("#") } }
    puts "wrote #{connections.size} connections, #{frames} frames to #{path}"
  end

  def quote(arg)
    arg.match?(%r{\A[\w@%+=:,./?&-]+\z}) ? arg : "'#{arg}'"
  end

  def display(args)
    args.map { |arg| quote(arg) }.join(" ").gsub(BIG_COOKIE, "big=<22000 characters of A-Za-z0-9-_>")
  end

  def via(mode)
    return "" if @client == "curl"

    " (#{mode == H1 ? "HTTP/1.1" : "HTTP/2"} to #{@client})"
  end

  def settle
    sleep 0.2
    @server.unclaimed.each { |label| note("not forwarded to the capture server: #{label.text}") }
  end

  # requests is a list of [label, curl arguments], joined with --next.
  def curl(mode, requests, stdin: nil, labels: true)
    @server.expect(requests.map { |label, _| Label.new("#{label}#{via(mode)}", false) }) if labels
    args = []
    requests.each_with_index do |(_, request), i|
      args << "--next" if i > 0
      args.concat(["-sS", "-o", "/dev/null", "-w", "%{http_code} ", "--max-time", "30", *mode, *request])
    end
    note("command: curl #{display(args)}#{" < #{stdin}" if stdin}")
    errors = File.join(ROOT, SCRATCH, "curl.err")
    output = IO.popen(["curl", *args], in: stdin || File::NULL, err: errors, chdir: ROOT, &:read)
    status = $?.exitstatus
    failure = ", curl exit status #{status}: #{File.read(errors).strip.tr("\n", " ")}" unless status.zero?
    note("result: http_code #{output.strip}#{failure}")
    settle
  end

  def h1(port, label, request, connect: false)
    @server.expect([Label.new("#{label} (HTTP/1.1 to #{@client})", connect)])
    note("command: raw HTTP/1.1 request to 127.0.0.1:#{port}: #{request.inspect}")
    note("result: #{raw_h1(port, request, whole: !connect)}")
    settle
  end

  def h2(port, label, fields, body = nil)
    @server.expect([Label.new("#{label} (HTTP/2 to #{@client})", false)])
    note(
      "command: raw HTTP/2 request to 127.0.0.1:#{port}, literal fields without Huffman coding: " \
      "#{fields.inspect}#{" and DATA #{body.inspect}" if body}",
    )
    note("result: #{raw_h2(port, fields, body)}")
    settle
  end

  def five(base)
    [
      ["GET /", ["#{base}/"]],
      ["GET with accept and query", ["-H", "accept: application/json", "#{base}/api/rooms/1/messages?before=42"]],
      [
        "POST JSON",
        ["-H", "content-type: application/json", "--data", '{"body":"hello"}', "#{base}/api/rooms/1/messages"],
      ],
      [
        "GET with authorization and cookie",
        ["-H", "authorization: Bearer abc.def.ghi", "-H", "cookie: session=s1; theme=dark", "#{base}/api/me"],
      ],
      ["GET with accept and query again", ["-H", "accept: application/json", "#{base}/api/rooms/1/messages?before=41"]],
    ]
  end

  def uploads(base, mode)
    File.binwrite(File.join(ROOT, UPLOAD), "0123456789abcdef" * 65_536)
    curl(mode, [["POST 1 MiB --data-binary @file", ["--data-binary", "@#{UPLOAD}", "#{base}/upload"]]])
    curl(
      mode,
      [[
        "POST 1 MiB --data-binary @file with Transfer-Encoding: chunked",
        ["-H", "Transfer-Encoding: chunked", "--data-binary", "@#{UPLOAD}", "#{base}/upload"],
      ]],
    )
    curl(mode, [["POST 1 MiB -T - from stdin", ["-X", "POST", "-T", "-", "#{base}/upload"]]], stdin: UPLOAD)
    curl(
      mode,
      [["POST 1 MiB --data-binary @- from stdin", ["--data-binary", "@-", "#{base}/upload"]]],
      stdin: UPLOAD,
    )
  end

  def three_cookies(base, mode)
    curl(
      mode,
      [["GET with three cookie headers", ["-H", "cookie: a=1", "-H", "cookie: b=2", "-H", "cookie: c=3", "#{base}/cookies"]]],
    )
  end

  def big_cookie(base, mode)
    curl(mode, [["GET with one #{BIG_COOKIE.bytesize}-byte cookie header", ["-H", "cookie: #{BIG_COOKIE}", "#{base}/cookies"]]])
  end

  def curl_forms
    base = "http://127.0.0.1:#{CAPTURE_PORT}"
    upload = File.join(SCRATCH, FORMS_FILE)
    File.write(File.join(ROOT, upload), "file data\n")
    data = ["--data-urlencode", "q=café au lait", "--data-urlencode", "tags[]=a&b", "--data-urlencode", "pct=100%"]
    curl(H2, [
      ["GET with --data-urlencode", ["-G", *data, "#{base}/curl/get"]],
      ["GET with a lone percent sign in the URL", ["#{base}/curl/typed?q=100%&x=café&y=%zz"]],
      ["POST with --data-urlencode", [*data, "#{base}/curl/urlencoded"]],
      ["POST with -F", ["-F", "title=café au lait", "-F", "upload=@\"#{upload.gsub("\\", "\\\\").gsub("\"", "\\\"")}\";type=text/plain", "#{base}/curl/multipart"]],
      ["POST with -d", ["-d", "hello", "#{base}/curl/string"]],
      ["GET with -b", ["-b", "sid=31d4d96e; theme=\"dark\"", "#{base}/curl/cookie"]],
      ["GET with -r 0-99", ["-r", "0-99", "#{base}/curl/range"]],
      ["GET with -r -500", ["-r", "-500", "#{base}/curl/range-suffix"]],
      ["GET with -r 0-0,-1", ["-r", "0-0,-1", "#{base}/curl/range-two"]],
      ["GET with -C 100", ["-C", "100", "#{base}/curl/range-resume"]],
    ])
  end

  # A client script that speaks HTTP/1.1 to HAProxy.
  def script_forms(command)
    @client_name = @client
    @client = "haproxy"
    with_proxy do |_, base|
      args = command.call(base)
      note("command: #{display(args)}")
      output = IO.popen(args, err: [:child, :out], chdir: ROOT, &:read)
      note("result: exit status #{$?.exitstatus}#{" output: #{output.strip.tr("\n", ";")}" unless output.strip.empty?}")
      sleep 0.3
    end
  ensure
    @client = @client_name
  end

  def node_run
    note(version(["node", "--version"]))
    script_forms(->(base) { ["node", "test/captures/tool/clients/forms.mjs", base] })
  end

  def python_run
    note(version(["python3", "--version"]))
    script_forms(->(base) { ["python3", "test/captures/tool/clients/forms.py", base] })
  end

  def ruby_run
    note(version(["ruby", "--version"]))
    script_forms(->(base) { ["ruby", "test/captures/tool/clients/forms.rb", base] })
  end

  def java_run
    note(IO.popen(["java", "-version"], err: [:child, :out], &:read).lines.first.to_s.strip)
    classes = File.join(SCRATCH, "java")
    FileUtils.mkdir_p(File.join(ROOT, classes))
    system("javac", "-encoding", "UTF-8", "-d", classes, "test/captures/tool/clients/Forms.java", chdir: ROOT) or abort "javac failed"
    script_forms(->(base) { ["java", "-cp", classes, "Forms", base] })
  end

  # A browser that a person drives: open the URL, wait for "done".
  def manual_run
    @client_name = @client
    @client = "haproxy"
    with_proxy do |_, base|
      note("the browser was opened by hand at #{base}/ and ran test/captures/tool/forms.html")
      $stderr.puts "Open #{base}/ in the browser, wait until the page says \"done\", then press Enter here."
      $stderr.puts "Type the browser name and version before Enter to record it in the file."
      answer = $stdin.gets.to_s.strip
      note("browser: #{answer}") unless answer.empty?
    end
  ensure
    @client = @client_name
  end
  alias firefox_run manual_run
  alias safari_run manual_run
  alias browser_run manual_run

  def curl_run
    return curl_forms if @scenario == FORMS

    base = "http://127.0.0.1:#{CAPTURE_PORT}"
    case @scenario
    when "plain", "bare", "table-size-0", "resize"
      curl(H2, five(base))
    when "upload"
      uploads(base, H2)
    when "cookies"
      three_cookies(base, H2)
      big_cookie(base, H2)
    when "repeat"
      post = ["--data", "{}", "#{base}/repeat"]
      [
        ["two accept", ["-H", "accept: text/html", "-H", "accept: application/json", "#{base}/repeat"]],
        ["two x-forwarded-for", ["-H", "x-forwarded-for: 192.0.2.1", "-H", "x-forwarded-for: 198.51.100.2", "#{base}/repeat"]],
        ["two content-type", ["-H", "content-type: application/json", "-H", "content-type: text/plain", *post]],
        ["two content-length", ["-H", "content-length: 2", "-H", "content-length: 2", *post]],
        ["two host", ["-H", "host: a.example", "-H", "host: b.example", "#{base}/repeat"]],
        ["field name with underscore", ["-H", "x_under: 1", "#{base}/repeat"]],
        ["value with leading and trailing spaces", ["-H", "x-space:   padded value  ", "#{base}/repeat"]],
      ].each { |request| curl(H2, [request]) }
    when "parallel"
      parallel(base, H2)
    end
  end

  def parallel(base, mode)
    urls = (1..4).map { |i| "#{base}/parallel/#{i}" }
    args = ["--parallel", "-s", "-o", "/dev/null", "--max-time", "30", *mode, *urls]
    note("the capture server delays each response by 0.5 s in this scenario")
    note("command: curl #{display(args)}")
    system("curl", *args, out: File::NULL, err: File::NULL)
    note("result: curl exit status #{$?.exitstatus}")
    sleep 0.2
  end

  def with_proxy(big: false)
    pid = nil
    if @client == "caddy"
      dir = File.join(ROOT, SCRATCH, "caddy")
      FileUtils.mkdir_p(dir)
      config = File.join(dir, "Caddyfile")
      File.write(config, <<~CFG)
        {
        	admin off
        	auto_https off
        	persist_config off
        	storage file_system #{dir}/storage
        	servers {
        		protocols h1 h2c
        	}
        }

        http://127.0.0.1:#{CADDY_PORT} {
        	reverse_proxy h2c://127.0.0.1:#{CAPTURE_PORT}
        }
      CFG
      note("proxy: caddy run --config #{SCRATCH}/caddy/Caddyfile --adapter caddyfile")
      note("caddy config: admin off; auto_https off; servers protocols h1 h2c; reverse_proxy h2c://127.0.0.1:#{CAPTURE_PORT}")
      env = { "XDG_DATA_HOME" => File.join(dir, "data"), "XDG_CONFIG_HOME" => File.join(dir, "config"), "HOME" => File.join(dir, "home") }
      log = File.join(dir, "caddy.log")
      pid = Process.spawn(env, CADDY, "run", "--config", config, "--adapter", "caddyfile", out: log, err: log)
      port = CADDY_PORT
    elsif @client == "nginx"
      prefix = File.join(ROOT, SCRATCH, "nginx")
      FileUtils.mkdir_p(prefix)
      config = File.join(ROOT, SCRATCH, "nginx.conf")
      File.write(config, nginx_config(big))
      note("proxy: nginx -p #{SCRATCH}/nginx -c #{SCRATCH}/nginx.conf")
      note(
        "nginx config: upstream with keepalive 16; proxy_http_version 2; proxy_set_header Host $http_host; " \
        "proxy_set_header Forwarded; proxy_buffering off; proxy_request_buffering off (on under /buffered/); " \
        "client_max_body_size 2m#{"; large_client_header_buffers 4 64k" if big}",
      )
      log = File.join(prefix, "stderr.log")
      pid = Process.spawn(NGINX, "-e", "stderr", "-p", prefix, "-c", config, out: log, err: log)
      port = NGINX_PORT
    else
      config = File.join(ROOT, SCRATCH, "haproxy.cfg")
      File.write(config, haproxy_config(big))
      note("proxy: haproxy -db -f #{SCRATCH}/haproxy.cfg")
      note(
        "haproxy config: mode http; backend with option forwarded proto host for and " \
        "server app 127.0.0.1:#{CAPTURE_PORT} proto h2#{"; global tune.bufsize 65536" if big}",
      )
      log = File.join(ROOT, SCRATCH, "haproxy.log")
      pid = Process.spawn(HAPROXY, "-db", "-f", config, out: log, err: log)
      port = HAPROXY_PORT
    end
    wait_for_port(port)
    yield port, "http://127.0.0.1:#{port}"
    sleep 0.3
  ensure
    stop_process(pid) if pid
  end

  def websocket(port, path)
    h1(
      port,
      "WebSocket upgrade GET #{path}",
      "GET #{path} HTTP/1.1\r\n" \
      "Host: 127.0.0.1:#{port}\r\n" \
      "Upgrade: websocket\r\n" \
      "Connection: Upgrade\r\n" \
      "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n" \
      "Sec-WebSocket-Version: 13\r\n" \
      "Sec-WebSocket-Protocol: chat\r\n" \
      "Origin: http://127.0.0.1:#{port}\r\n\r\n",
      connect: true,
    )
  end

  def repeat_h1(port)
    host = "Host: 127.0.0.1:#{port}\r\n"
    get = "GET /repeat HTTP/1.1\r\n"
    post = "POST /repeat HTTP/1.1\r\n"
    close = "Connection: close\r\n"
    [
      ["two accept", "#{get}#{host}Accept: text/html\r\nAccept: application/json\r\n#{close}\r\n"],
      ["two x-forwarded-for", "#{get}#{host}X-Forwarded-For: 192.0.2.1\r\nX-Forwarded-For: 198.51.100.2\r\n#{close}\r\n"],
      [
        "two content-type",
        "#{post}#{host}Content-Type: application/json\r\nContent-Type: text/plain\r\nContent-Length: 2\r\n#{close}\r\n{}",
      ],
      ["two content-length, same value", "#{post}#{host}Content-Length: 2\r\nContent-Length: 2\r\n#{close}\r\n{}"],
      ["two content-length, different values", "#{post}#{host}Content-Length: 2\r\nContent-Length: 3\r\n#{close}\r\n{}"],
      ["two host, same value", "#{get}#{host}#{host}#{close}\r\n"],
      ["two host, different values", "#{get}#{host}Host: other.example\r\n#{close}\r\n"],
      ["field name with underscore", "#{get}#{host}x_under: 1\r\n#{close}\r\n"],
      ["value with leading and trailing spaces", "#{get}#{host}X-Space:   padded value  \r\n#{close}\r\n"],
    ].each { |label, request| h1(port, label, request) }
  end

  def repeat_h2(port)
    authority = "127.0.0.1:#{port}"
    start = ->(method, with_authority = true) {
      fields = [[":method", method], [":scheme", "http"], [":path", "/repeat"]]
      fields << [":authority", authority] if with_authority
      fields
    }
    get = start.call("GET")
    post = start.call("POST")
    [
      ["two accept", get + [["accept", "text/html"], ["accept", "application/json"]]],
      ["two x-forwarded-for", get + [["x-forwarded-for", "192.0.2.1"], ["x-forwarded-for", "198.51.100.2"]]],
      ["two content-type", post + [["content-type", "application/json"], ["content-type", "text/plain"]], "{}"],
      ["two content-length, same value", post + [["content-length", "2"], ["content-length", "2"]], "{}"],
      ["two content-length, different values", post + [["content-length", "2"], ["content-length", "3"]], "{}"],
      [":authority and host, same value", get + [["host", authority]]],
      [":authority and host, different values", get + [["host", "other.example"]]],
      ["host and no :authority", start.call("GET", false) + [["host", authority]]],
      ["two host and no :authority, different values", start.call("GET", false) + [["host", authority], ["host", "other.example"]]],
      ["field name with underscore", get + [["x_under", "1"]]],
      ["value with leading and trailing spaces", get + [["x-space", "  padded value  "]]],
    ].each { |label, fields, body| h2(port, label, fields, body) }
  end

  def proxy_run
    case @scenario
    when "plain", "bare", "table-size-0", "resize"
      with_proxy do |port, base|
        curl(H1, five(base))
        curl(H2, five(base))
        websocket(port, "/cable") if %w[haproxy caddy].include?(@client) && @scenario == "plain"
      end
    when "upload"
      with_proxy do |_, base|
        uploads(base, H1)
        uploads(base, H2)
        if @client == "nginx"
          uploads("#{base}/buffered", H1)
          uploads("#{base}/buffered", H2)
        end
      end
    when "cookies"
      with_proxy do |_, base|
        [H1, H2].each do |mode|
          three_cookies(base, mode)
          big_cookie(base, mode)
        end
      end
      note("second proxy run with larger header buffers")
      with_proxy(big: true) do |_, base|
        big_cookie(base, H1)
        big_cookie(base, H2)
      end
    when "repeat"
      with_proxy do |port, _|
        repeat_h1(port)
        repeat_h2(port)
      end
    when "parallel"
      with_proxy do |_, base|
        parallel(base, H2)
        parallel(base, H1)
        parallel(base, H2)
      end
    end
  end
  alias haproxy_run proxy_run
  alias nginx_run proxy_run
  alias caddy_run proxy_run

  def chrome_run
    abort "chrome supports the plain, forms and websocket scenarios only" unless ["plain", FORMS, WEBSOCKET].include?(@scenario)

    @client = "haproxy"
    with_proxy do |_, base|
      profile =File.join(ROOT, SCRATCH, "chrome-profile")
      args = [
        "--headless=new", "--disable-gpu", "--no-first-run", "--disable-background-networking",
        "--user-data-dir=#{SCRATCH}/chrome-profile", "--dump-dom", "#{base}/",
      ]
      if @scenario == WEBSOCKET
        args.delete("--dump-dom")
        note("headless Chrome ran test/captures/tool/websocket.html and was stopped after 6 s")
      elsif @scenario == FORMS
        args[args.index("--dump-dom")] = "--virtual-time-budget=20000"
        args.insert(-2, "--dump-dom")
        note("headless Chrome ran test/captures/tool/forms.html")
      else
        @server.expect([Label.new("GET / (headless Chrome, HTTP/1.1 to haproxy)", false)])
        note("Chrome requests /favicon.ico on its own after the page")
      end
      note("command: #{display([CHROME, *args])}")
      FileUtils.rm_rf(profile)
      pid = Process.spawn(CHROME, *args, out: File::NULL, err: File::NULL, chdir: ROOT, pgroup: true)
      begin
        Timeout.timeout(@scenario == WEBSOCKET ? 6 : 30) { Process.wait(pid) }
        note("result: chrome exit status #{$?.exitstatus}")
      rescue Timeout::Error
        note("result: chrome did not exit in 30 s and was killed") unless @scenario == WEBSOCKET
        Process.kill("KILL", pid)
        Process.wait(pid)
      ensure
        begin
          Process.kill("KILL", -pid)
        rescue Errno::ESRCH, Errno::EPERM
          nil
        end
        FileUtils.rm_rf(profile)
      end
      @server.unclaimed
    end
  ensure
    @client = "chrome"
  end
end

def matrix
  runs = []
  %w[curl haproxy nginx].each do |client|
    SCENARIOS.each { |scenario| runs << [client, scenario] }
  end
  runs << ["chrome", "plain"] if File.exist?(CHROME)
  runs
end

if ARGV == ["all"]
  matrix.each { |client, scenario| Run.new(client, scenario).call }
elsif ARGV.size == 2 && CLIENTS.include?(ARGV[0]) && SCENARIOS.include?(ARGV[1])
  Run.new(ARGV[0], ARGV[1]).call
elsif ARGV.size == 2 && FORMS_CLIENTS.include?(ARGV[0]) && ARGV[1] == FORMS
  Run.new(ARGV[0], ARGV[1]).call
elsif ARGV == ["chrome", WEBSOCKET]
  Run.new(ARGV[0], ARGV[1]).call
else
  abort "usage: ruby #{$PROGRAM_NAME} #{CLIENTS.join("|")} #{SCENARIOS.join("|")}\n       ruby #{$PROGRAM_NAME} all"
end
