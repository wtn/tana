# Soak and live-operations run of a `tana serve` cluster over TLS.
# Clients send HTTP/2 and HTTP/1.1 requests, multipart uploads,
# WebSocket echoes, SSE streams, slow reads, cancellations and
# disconnects, while workers recycle after --worker-max-requests and
# an operations thread sends SIGUSR1, rotates the TLS certificate
# with `ctl reload`, sends SIGUSR2 and saturates the pool. A sampler
# records RSS, the macOS footprint, open FDs, temp files and the
# cluster metrics. After a quiet period the run checks for failures,
# leaks and recovery, prints a summary, and exits 1 when a check fails.
#
#   ruby bench/soak.rb [--duration SECONDS] [--workers COUNT] [--report PATH]
#                      [--max-requests COUNT] [--max-rss-growth RATIO] [--keep]
require "json"
require "openssl"
require "optparse"
require "rbconfig"
require "socket"
require "tmpdir"
require "fileutils"

ROOT = File.expand_path("..", __dir__)
$LOAD_PATH.unshift(File.join(ROOT, "lib"))
require "tana/client"
require "tana/websocket"

OPTIONS = { duration: 60.0, workers: 2, client_groups: 1, report: nil, max_requests: 2000, max_rss_growth: 1.5, keep: false }
OptionParser.new do |parser|
  parser.on("--binary PATH", "Compiled bench/soak_server.rb with --workers 1") { |path| OPTIONS[:binary] = path }
  parser.on("--cli PATH", "Compiled bench/soak_cli.rb, in place of exe/tana") { |path| OPTIONS[:cli] = File.expand_path(path) }
  parser.on("--reactor", "Run the CRuby fiber reactor") { OPTIONS[:reactor] = true }
  parser.on("--duration SECONDS", Float) { |value| OPTIONS[:duration] = value }
  parser.on("--workers COUNT", Integer) { |value| OPTIONS[:workers] = value }
  parser.on("--client-groups COUNT", Integer, "Sets of nine client threads") do |value|
    raise OptionParser::InvalidArgument, "client groups must be positive" unless value.positive?

    OPTIONS[:client_groups] = value
  end
  parser.on("--report PATH") { |value| OPTIONS[:report] = value }
  parser.on("--max-requests COUNT", Integer) { |value| OPTIONS[:max_requests] = value }
  parser.on("--max-rss-growth RATIO", Float) { |value| OPTIONS[:max_rss_growth] = value }
  parser.on("--keep") { OPTIONS[:keep] = true }
  parser.on("--pause SECONDS", Float) { |value| OPTIONS[:pause] = value }
  parser.on("--skip OPERATIONS", Array) { |value| OPTIONS[:skip] = value.map(&:to_sym) }
end.parse!

abort "--reactor requires the CRuby CLI" if OPTIONS[:reactor] && (OPTIONS[:binary] || OPTIONS[:cli])
if OPTIONS[:binary]
  abort "--binary requires --workers 1" unless OPTIONS[:workers] == 1
  OPTIONS[:skip] = Array(OPTIONS[:skip]) | [:rotate_certificate]
end
if OPTIONS[:workers] == 1
  OPTIONS[:max_requests] = 0
  OPTIONS[:skip] = Array(OPTIONS[:skip]) | [:rolling_restart, :reexec]
end

APP = <<~RUBY.freeze
  require #{File.join(__dir__, "soak_app").inspect}
  Tana.app = SoakApp.new
  SoakApp.configure(Tana.config)
RUBY

KEY = "\x37\xfa\x21\x3d".b.freeze
BOUNDARY = "tana-soak-boundary".freeze
SHORT = [:h2, :h1, :upload].freeze
RSS_RAMP = 15.0

def now
  Process.clock_gettime(Process::CLOCK_MONOTONIC)
end

def certificate(name, key, issuer, issuer_key, serial)
  one = OpenSSL::X509::Certificate.new
  one.version = 2
  one.serial = serial
  one.subject = OpenSSL::X509::Name.parse(name)
  one.issuer = issuer ? issuer.subject : one.subject
  one.public_key = key
  one.not_before = Time.now - 60
  one.not_after = Time.now + 86_400
  extensions = OpenSSL::X509::ExtensionFactory.new
  extensions.subject_certificate = one
  extensions.issuer_certificate = issuer || one
  one.add_extension(extensions.create_extension("basicConstraints", issuer ? "CA:FALSE" : "CA:TRUE", true))
  one.add_extension(extensions.create_extension("subjectAltName", "DNS:localhost,IP:127.0.0.1")) if issuer
  one.sign(issuer_key || key, "SHA256")
  one
end

# Outcomes of the clients and the operations, shared by the threads.
class Tally
  attr_reader :counts, :failures, :windows

  def initialize
    @mutex = Mutex.new
    @counts = Hash.new { |hash, key| hash[key] = Hash.new(0) }
    @failures = Hash.new(0)
    @refusals = []
    @windows = []
  end

  def add(kind, outcome, detail = nil)
    @mutex.synchronize do
      @counts[kind][outcome] += 1
      @failures["#{kind} #{outcome}: #{detail.gsub(/\d{4,}(\.\d+)?/, "N")}"] += 1 if detail
      @refusals << now if outcome == :refused
    end
  end

  # The refusals outside the windows of the operation (with 3 s of
  # slack).
  def refusals_outside(name)
    @mutex.synchronize do
      @refusals.count { |at| @windows.none? { |w| w[:name] == name && at >= w[:from] && at <= w[:to] + 3.0 } }
    end
  end

  def window(name, started, finished = nil)
    entry = { name: name, from: started, to: finished || Float::INFINITY }
    @mutex.synchronize { @windows << entry }
    return unless block_given?

    begin
      yield
    ensure
      @mutex.synchronize { entry[:to] = now }
    end
  end

  # The operation windows (with 3 s of slack) around at.
  def during(at)
    @mutex.synchronize { @windows.select { |w| at >= w[:from] && at <= w[:to] + 3.0 }.map { |w| w[:name] }.uniq }
  end
end

# An HTTP/2 stream reset with REFUSED_STREAM, the 503 of HTTP/2.
class Refused < StandardError
end

# An HTTP/1.1 connection over TLS.
class H1
  attr_reader :io

  def initialize(io)
    @io = io
    @buffer = "".b
  end

  def request(method, path, fields = {}, body = nil)
    head = +"#{method} #{path} HTTP/1.1\r\nhost: localhost\r\n"
    fields.each { |name, value| head << "#{name}: #{value}\r\n" }
    head << "content-length: #{body.bytesize}\r\n" if body
    head << "\r\n"
    @io.write(body ? head + body : head)
    status, headers = read_head
    [status, headers, read_body(headers)]
  end

  def read_head
    fill until (at = @buffer.index("\r\n\r\n"))
    lines = @buffer.slice!(0, at + 4).split("\r\n")
    headers = lines.drop(1).to_h do |line|
      name, value = line.split(":", 2)
      [name.downcase, value.to_s.strip]
    end
    [lines[0].split(" ")[1].to_i, headers]
  end

  def read_body(headers, &chunk)
    if headers["content-length"]
      read_exact(headers["content-length"].to_i)
    elsif headers["transfer-encoding"].to_s.include?("chunked")
      body = "".b
      while true
        fill until (at = @buffer.index("\r\n"))
        size = @buffer.slice!(0, at + 2).to_i(16)
        part = read_exact(size + 2).byteslice(0, size)
        break if size == 0

        chunk&.call(part)
        body << part
      end
      body
    else
      "".b
    end
  end

  def read_exact(size)
    fill while @buffer.bytesize < size
    @buffer.slice!(0, size)
  end

  def fill
    @buffer << @io.readpartial(65_536)
  end

  def close
    @io.close
  rescue IOError, SystemCallError, OpenSSL::SSL::SSLError
    nil
  end
end

# Sends close_notify, then reads to the end of TCP before the close.
# A close with the close_notify of the server unread needs a reset
# from the kernel, and FreeBSD limits resets per second
# (net.inet.icmp.icmplim): past the limit the server socket stays in
# LAST_ACK and a later connect from the same port times out.
module DrainedClose
  def close
    tcp = to_io
    self.sync_close = false
    super
    tcp.close_write
    deadline = now + 1
    until (data = tcp.read_nonblock(65_536, exception: false)).nil?
      break if now > deadline || (data == :wait_readable && !tcp.wait_readable(0.1))
    end
  rescue IOError, SystemCallError, OpenSSL::SSL::SSLError
    nil
  ensure
    tcp&.close
  end
end

class Soak
  def initialize(options)
    @options = options
    @dir = Dir.mktmpdir("tana-soak", "/tmp")
    @tmp = File.join(@dir, "tmp")
    Dir.mkdir(@tmp)
    @pidfile = File.join(@dir, "tana.pid")
    @control = File.join(@dir, "ctl.sock")
    @log = File.join(@dir, "tana.log")
    @tally = Tally.new
    @samples = []
    @operations = []
    @stop = false
    write_files
    @port = free_port
  end

  def free_port
    server = TCPServer.new("127.0.0.1", 0)
    server.local_address.ip_port
  ensure
    server&.close
  end

  def write_files
    ca_key = OpenSSL::PKey::EC.generate("prime256v1")
    ca = certificate("/CN=Tana Soak CA", ca_key, nil, nil, 1)
    @leaves = [2, 3].map do |serial|
      key = OpenSSL::PKey::EC.generate("prime256v1")
      { serial: serial, chain: certificate("/CN=localhost", key, ca, ca_key, serial).to_pem + ca.to_pem, key: key.to_pem }
    end
    File.write(File.join(@dir, "ca.pem"), ca.to_pem)
    File.write(File.join(@dir, "app.rb"), APP)
    install_leaf(@leaves[0])
    @contexts = { "h2" => context("h2"), "http/1.1" => context("http/1.1") }
  end

  def install_leaf(leaf)
    File.write(File.join(@dir, "chain.pem.tmp"), leaf[:chain])
    File.write(File.join(@dir, "key.pem.tmp"), leaf[:key])
    File.rename(File.join(@dir, "chain.pem.tmp"), File.join(@dir, "chain.pem"))
    File.rename(File.join(@dir, "key.pem.tmp"), File.join(@dir, "key.pem"))
    @leaf = leaf
  end

  def context(alpn)
    context = OpenSSL::SSL::SSLContext.new
    context.verify_mode = OpenSSL::SSL::VERIFY_PEER
    context.ca_file = File.join(@dir, "ca.pem")
    context.alpn_protocols = [alpn]
    context
  end

  def tls(alpn)
    tcp = Socket.tcp("127.0.0.1", @port, connect_timeout: 5)
    tcp.timeout = 10
    ssl = OpenSSL::SSL::SSLSocket.new(tcp, @contexts[alpn])
    ssl.hostname = "localhost"
    ssl.sync_close = true
    ssl.connect
    ssl.extend(DrainedClose)
  rescue StandardError
    tcp&.close
    raise
  end

  def h2
    client = Tana::Client.new(tls("h2"), timeout: 10.0)
    client.start
    client
  rescue StandardError
    client&.close
    raise
  end

  # A response with status 0 ended with the connection (GOAWAY).
  def h2_get(client, path, fields = [])
    response = client.request("GET", path, [[":scheme", "https"], *fields])
    if response.status.zero?
      raise Refused if response.reset_code == 7
      raise IOError, "stream reset with code #{response.reset_code}" if response.reset_code.to_i > 0

      goaway = client.instance_variable_get(:@goaway_code)
      raise IOError, goaway >= 0 ? "GOAWAY with code #{goaway}" : "connection ended before the response"
    end

    response
  end

  def supervisor
    return @server if @options[:binary]

    File.read(@pidfile).to_i
  rescue SystemCallError
    0
  end

  def worker_pids(pid = supervisor)
    return [] if pid <= 0

    return [pid] if @options[:workers] == 1

    IO.popen(["pgrep", "-P", pid.to_s], &:read).split.map(&:to_i)
  end

  def ctl(command)
    JSON.parse(Tana::Server::Control.send_command(@control, command))
  rescue StandardError => e
    { "ok" => false, "error" => e.message }
  end

  def start_binary
    @server = Process.spawn(
      { "TMPDIR" => @tmp }, @options[:binary], @port.to_s, File.join(@dir, "chain.pem"), File.join(@dir, "key.pem"),
      out: [@log, "a"], err: [:child, :out],
    )
    Process.detach(@server)
    ready = wait_until(10) do
      metrics["requests_total"]
    rescue Errno::ECONNREFUSED
      nil
    end
    raise "compiled server failed to start, see #{@log}" unless ready
  end

  def start_server
    return start_binary if @options[:binary]

    require "tana/server/control"
    program = @options[:cli] ? [@options[:cli]] : [RbConfig.ruby, "-I", File.join(ROOT, "lib"), File.join(ROOT, "exe/tana")]
    command = [
      *program, "serve", File.join(@dir, "app.rb"),
      "--port", @port.to_s, "--h1", "--h2", "--workers", @options[:workers].to_s, "--worker-max-requests", @options[:max_requests].to_s,
      "--tls-cert", File.join(@dir, "chain.pem"), "--tls-key", File.join(@dir, "key.pem"),
      "--pidfile", @pidfile, "--control-unix", @control, "--metrics-path", "/metrics", "--health-path", "/up",
    ]
    command << "--reactor" if @options[:reactor]
    @server = Process.spawn({ "TMPDIR" => @tmp }, *command, out: [@log, "a"], err: [:child, :out])
    Process.detach(@server)
    deadline = now + 20
    loop do
      status = ctl("status")
      break if @options[:workers] == 1 ? status["healthy"] : status["workers_live"] == @options[:workers]
      raise "tana did not start, see #{@log}" if now > deadline

      sleep 0.1
    end
  end

  # Runs block in a loop on a thread until the end of the traffic.
  def client(kind)
    Thread.new do
      until @stop
        begin
          yield
        rescue StandardError => e
          @tally.add(kind, :error, "#{e.class}: #{e.message} during #{@tally.during(now).inspect}")
          sleep 0.05
        end
      end
    end
  end

  # A short request: a failed connection is retried once on a new
  # connection, as a proxy retries an idempotent request after GOAWAY
  # or a closed connection. The block gets true for the retry.
  def short(kind)
    attempt = 0
    begin
      status = begin
        yield(attempt > 0)
      rescue Refused
        503
      end
      if status == 503
        @tally.add(kind, :refused)
      elsif status.between?(200, 299)
        @tally.add(kind, attempt.zero? ? :ok : :retried)
      else
        @tally.add(kind, :bad_status, "status #{status}")
      end
    rescue StandardError => e
      attempt += 1
      retry if attempt == 1 && !@stop

      at = now
      if refused_handshake?(e, at)
        @tally.add(kind, :refused)
      else
        @tally.add(kind, :failed, "#{e.class}: #{e.message} during #{@tally.during(at).inspect}")
      end
      sleep 0.05
    end
  end

  # At the connection limit the server closes an accepted socket before
  # the TLS handshake, so a refusal during the saturation is a handshake
  # that ends early, where a request past the limit of the pool gets 503.
  def refused_handshake?(error, at)
    error.is_a?(OpenSSL::SSL::SSLError) && error.message.include?("SSL_connect") && @tally.during(at).include?(:saturate)
  end

  def start_clients
    @threads = []
    @options[:client_groups].times { start_client_group }
  end

  def start_client_group
    2.times do
      @threads << client(:h2) do
        client = nil
        begin
          20.times do |i|
            break if @stop

            short(:h2) do |fresh|
              client&.close if fresh
              client = h2 if fresh || client.nil?
              h2_get(client, i % 5 == 0 ? "/big" : "/").status
            end
          end
        ensure
          client&.close
        end
      end
    end
    2.times do
      @threads << client(:h1) do
        connection = nil
        begin
          20.times do |i|
            break if @stop

            short(:h1) do |fresh|
              connection&.close if fresh
              connection = H1.new(tls("http/1.1")) if fresh || connection.nil?
              status, headers, = connection.request("GET", i.even? ? "/" : "/big")
              if headers["connection"].to_s.include?("close")
                connection.close
                connection = nil
              end
              status
            end
          end
        ensure
          connection&.close
        end
      end
    end
    @threads << client(:upload) do
      body = "--#{BOUNDARY}\r\ncontent-disposition: form-data; name=\"file\"; filename=\"soak.bin\"\r\n" \
             "content-type: application/octet-stream\r\n\r\n#{"u" * 2_097_152}\r\n--#{BOUNDARY}--\r\n"
      short(:upload) do
        connection = H1.new(tls("http/1.1"))
        begin
          status, _, reply = connection.request("POST", "/upload", { "content-type" => "multipart/form-data; boundary=#{BOUNDARY}" }, body)
          raise "upload answered #{reply.inspect}" if status == 200 && reply != "2097152"

          status
        ensure
          connection.close
        end
      end
      abandon_upload(body)
    end
    @threads << client(:websocket) { websocket }
    @threads << client(:sse) { sse }
    @threads << client(:slow_reader) { slow_reader }
    scenario = 0
    @threads << client(:disconnect) do
      disconnects(scenario)
      scenario = (scenario + 1) % 5
    end
  end

  def abandon_upload(body)
    io = tls("http/1.1")
    io.write("POST /upload HTTP/1.1\r\nhost: localhost\r\ncontent-type: multipart/form-data; boundary=#{BOUNDARY}\r\n" \
             "content-length: #{body.bytesize}\r\n\r\n")
    io.write(body.byteslice(0, 524_288))

    io.close
    @tally.add(:upload, :abandoned)
  ensure
    io&.close
  end

  def websocket
    connection = H1.new(tls("http/1.1"))
    key = ["tana-soak-key-16"].pack("m0")
    connection.io.write("GET /ws HTTP/1.1\r\nhost: localhost\r\nupgrade: websocket\r\nconnection: Upgrade\r\n" \
                        "sec-websocket-key: #{key}\r\nsec-websocket-version: 13\r\n\r\n")
    status, = connection.read_head
    return @tally.add(:websocket, :bad_status, "status #{status}") unless status == 101

    abrupt = rand < 0.25
    10.times do |i|
      message = "message #{i}"
      connection.io.write(Tana::WebSocket.append_masked("".b, Tana::WebSocket::TEXT, message, true, KEY))
      head = connection.read_exact(2)
      size = head.getbyte(1) & 0x7f
      size = connection.read_exact(2).unpack1("n") if size == 126
      payload = connection.read_exact(size)
      if head.getbyte(0) & 0x0f == Tana::WebSocket::CLOSE
        return @tally.add(:websocket, payload.unpack1("n") == 1001 ? :going_away : :closed, "close #{payload.unpack1("n")}")
      end
      raise "websocket echo #{payload.inspect}" unless payload == message
    end
    if abrupt
      @tally.add(:websocket, :abrupt)
    else
      connection.io.write(Tana::WebSocket.append_masked("".b, Tana::WebSocket::CLOSE, [1000].pack("n"), true, KEY))
      connection.read_exact(2)
      @tally.add(:websocket, :ok)
    end
  ensure
    connection&.close
  end

  def sse
    connection = H1.new(tls("http/1.1"))
    connection.io.write("GET /sse HTTP/1.1\r\nhost: localhost\r\naccept: text/event-stream\r\n\r\n")
    status, headers = connection.read_head
    return @tally.add(:sse, :bad_status, "status #{status} during #{@tally.during(now).inspect}") unless status == 200

    events = 0
    give_up = rand < 0.25 ? 3 : nil
    catch(:done) do
      connection.read_body(headers) do |part|
        events += part.scan("data: ").length
        throw :done if give_up && events >= give_up
      end
    end
    if give_up
      @tally.add(:sse, :abandoned)
    elsif events == 20
      @tally.add(:sse, :ok)
    else
      @tally.add(:sse, :short, "#{events} events")
    end
  ensure
    connection&.close
  end

  def slow_reader
    io = tls("http/1.1")
    io.write("GET /big HTTP/1.1\r\nhost: localhost\r\nconnection: close\r\n\r\n")
    total = 0
    limit = rand < 0.5 ? 262_144 : 1_200_000
    while total < limit
      chunk = io.readpartial(16_384)
      total += chunk.bytesize
      sleep 0.01
    end
  rescue EOFError
    @tally.add(:slow_reader, total >= 1_048_576 ? :ok : :short)
  else
    @tally.add(:slow_reader, :abandoned)
  ensure
    io&.close
  end

  def disconnects(scenario)
    case scenario
    when 0
      io = tls("http/1.1")
      io.write("GET / HTTP/1.1\r\nhost: loc")
      @tally.add(:disconnect, :partial_head)
    when 1
      tcp = Socket.tcp("127.0.0.1", @port, connect_timeout: 5)
      tcp.write("\x16\x03\x01\x00\x05garbage".b)
      @tally.add(:disconnect, :bad_handshake)
    when 2, 3
      client = h2
      begin
        if scenario == 2
          client.send_headers(1, [[":method", "GET"], [":scheme", "https"], [":authority", "localhost"], [":path", "/slow"]], true)
        else
          client.send_headers(1, [[":method", "POST"], [":scheme", "https"], [":authority", "localhost"], [":path", "/upload"]], false)
          client.send_data(1, "u" * 16_384, false)
          sleep 0.1
        end
        client.send_frame(3, 0, 1, [8].pack("N"))
        short(:h2) do |fresh|
          if fresh
            client.close
            client = h2
          end
          h2_get(client, "/").status
        end
        @tally.add(:disconnect, scenario == 2 ? :cancelled_stream : :cancelled_upload)
      ensure
        client.close
      end
    else
      tcp = Socket.tcp("127.0.0.1", @port, connect_timeout: 5)
      @tally.add(:disconnect, :idle_close)
    end
    sleep 0.02
  ensure
    io&.close
    tcp&.close
  end

  def metrics
    client = h2
    JSON.parse(h2_get(client, "/metrics", [["accept", "application/json"]]).body)
  ensure
    client&.close
  end

  def footprint_kb(pid)
    return nil unless RUBY_PLATFORM.include?("darwin")

    out = IO.popen(["footprint", "-p", pid.to_s], err: File::NULL, &:read)
    match = out.match(/Footprint: ([\d.]+) (KB|MB|GB)/)
    return nil unless match

    match[1].to_f * { "KB" => 1, "MB" => 1024, "GB" => 1_048_576 }[match[2]]
  rescue SystemCallError
    nil
  end

  def fd_count(pid)
    if RUBY_PLATFORM.include?("linux")
      begin
        return Dir.children("/proc/#{pid}/fd").length
      rescue Errno::ENOENT
        return nil
      end
    end
    if RUBY_PLATFORM.include?("bsd")
      files = IO.popen(["fstat", "-p", pid.to_s], err: File::NULL, &:read)
      return files.lines.count { |line| line.split[3].to_s.match?(/\A\d/) }
    end

    files = IO.popen(["lsof", "-n", "-P", "-Ff", "-p", pid.to_s], err: File::NULL, &:read)
    files.each_line.count { |line| line.match?(/\Af\d/) }
  end

  def worker_temp_files
    files = {}
    Dir.each_child(@tmp) do |name|
      next if name.start_with?("tana-metrics")

      bytes = File.size(File.join(@tmp, name))
      pid = name[/\Atana-upload\d+-(\d+)-/, 1] || "unknown"
      row = files[pid] ||= { count: 0, bytes: 0 }
      row[:count] += 1
      row[:bytes] += bytes
    rescue Errno::ENOENT
      next
    end
    files
  end

  def worker_body_bytes(workers, data)
    return { workers.first => data["body_buffered_bytes"] } if @options[:workers] == 1

    result = {}
    Dir.glob(File.join(@tmp, "tana-metrics*", "worker-*")).each do |path|
      pid = path.split("-").last.to_i
      bytes = File.read(path)[/^stat body_buffered_bytes (\d+)$/, 1]
      result[pid] = bytes.to_i if bytes && workers.include?(pid)
    rescue Errno::ENOENT
      next
    end
    result
  end

  def sample(footprint: false, quiet: false)
    pid = supervisor
    workers = worker_pids(pid)
    pids = [pid, *workers].uniq
    # The ps of OpenBSD takes one process for -p, and the ps of NetBSD
    # takes one keyword for each -o that ends in "=".
    memory = IO.popen(["ps", "-ax", "-o", "pid=", "-o", "rss="], &:read).lines.to_h { |line| line.split.map(&:to_i) }.slice(*pids)
    files = worker_temp_files
    # The supervisor may still hold its end of the control socket after ctl returns.
    supervisor_fds = fd_count(pid) if quiet && @options[:workers] > 1
    # The metrics request itself opens a connection. During cooldown
    # read the supervisor snapshots through the UNIX control socket.
    data = begin
      if quiet && @options[:binary]
        # The standalone server has no control socket. Exclude this scrape.
        metrics.tap { |values| values["connections_active"] -= 1 }
      elsif quiet
        stats = ctl("stats")["stats"] || {}
        @options[:workers] == 1 ? stats : stats.fetch("aggregate", {})
      else
        metrics
      end
    rescue StandardError
      {}
    end
    entry = {
      at: now.round(2),
      supervisor: pid,
      workers: workers.length,
      rss_kb: memory.values.sum,
      worker_rss_kb: memory.slice(*workers),
      worker_fds: workers.filter_map { |one| fd_count(one) },
      worker_temp_files: files,
      temp_files: files.values.sum { |row| row[:count] },
      temp_bytes: files.values.sum { |row| row[:bytes] },
      connections_active: data["connections_active"],
      requests_active: data["requests_active"],
      fibers_active: data["fibers_active"],
      body_buffered_bytes: data["body_buffered_bytes"],
      body_spooled_bytes: data["body_spooled_bytes"],
      worker_body_buffered_bytes: worker_body_bytes(workers, data),
      pool_queued: data["pool_queued"],
      pool_rejected_total: data["pool_rejected_total"],
      refused_handshakes: data["events"]&.fetch("refused.handshake", 0),
      requests_total: data["requests_total"],
      workers_reporting: @options[:workers] == 1 && data.key?("requests_total") ? 1 : data["workers_reporting"],
    }
    entry[:supervisor_fds] = supervisor_fds if supervisor_fds
    entry[:footprint_kb] = pids.sum { |one| footprint_kb(one).to_f }.round if footprint
    @samples << entry
    entry
  end

  # Marks a window for each worker recycle that tana logs.
  def start_log_watcher
    @watcher = Thread.new do
      offset = 0
      until @stop
        text = File.exist?(@log) ? File.binread(@log, nil, offset) || "" : ""
        offset += text.bytesize
        text.scan(/reached .*recycling|rolling restart|re-execing/) do |line|
          at = now
          @tally.window(line.include?("reached") ? :recycle : :restart, at, at + 3.0)
        end
        sleep 0.1
      end
    end
  end

  # The TCP sockets of the workers with their states, for a run that
  # ends with open connections.
  def worker_sockets
    worker_pids.to_h do |pid|
      [pid, IO.popen(["lsof", "-a", "-n", "-P", "-iTCP", "-p", pid.to_s], err: File::NULL, &:read).lines.drop(1).map { |line| line.split[7..].join(" ") }]
    end
  end

  def start_sampler
    @sampler = Thread.new do
      tick = 0
      until @stop
        begin
          sample(footprint: (tick % 5).zero?)
        rescue StandardError => e
          @tally.add(:sampler, :error, "#{e.class}: #{e.message}")
        end
        tick += 1
        sleep 1
      end
    end
  end

  def operation(name)
    started = now
    result = @tally.window(name, started) { yield }
    finished = now
    @operations << { name: name, seconds: (finished - started).round(2) }.merge(result)
  rescue StandardError => e
    @operations << { name: name, ok: false, error: "#{e.class}: #{e.message}" }
  end

  def wait_until(timeout)
    deadline = now + timeout
    until (value = yield)
      return nil if now > deadline

      sleep 0.1
    end
    value
  end

  # The pids in the worker slots, without the workers that drain.
  def slot_pids
    ctl("stats").fetch("stats", {}).fetch("worker_pids", []).sort
  end

  def rolling_restart
    before = slot_pids
    Process.kill("USR1", supervisor)
    replaced = wait_until(30) do
      pids = slot_pids
      pids.length == @options[:workers] && (pids & before).empty?
    end
    { ok: !replaced.nil?, before: before, after: slot_pids }
  end

  def rotate_certificate
    leaf = @leaves.find { |one| one[:serial] != @leaf[:serial] }
    install_leaf(leaf)
    reply = ctl("reload")
    served = wait_until(10) do
      io = tls("h2")
      serial = io.peer_cert.serial.to_i
      io.close
      serial == leaf[:serial]
    end
    { ok: reply["ok"] == true && !served.nil?, serial: leaf[:serial] }
  end

  def reexec
    before = supervisor
    Process.kill("USR2", before)
    changed = wait_until(30) do
      pid = supervisor
      pid != before && pid > 0 && ctl("status")["workers_live"] == @options[:workers]
    end
    { ok: !changed.nil?, before: before, after: supervisor }
  end

  def saturate
    statuses = Queue.new
    burst = Array.new(96) do
      Thread.new do
        connection = H1.new(tls("http/1.1"))
        statuses << connection.request("GET", "/slow")[0]
      rescue StandardError => e
        statuses << e.class.name
      ensure
        connection&.close
      end
    end
    burst.each(&:join)
    counts = Hash.new(0)
    counts[statuses.pop] += 1 until statuses.empty?
    burst_end = now
    recovered = wait_until(10) do
      connection = H1.new(tls("http/1.1"))
      ok = connection.request("GET", "/")[0] == 200
      stats = metrics
      ok && (@options[:reactor] ? stats["fibers_active"].to_i > 0 : stats["pool_queued"] == 0)
    rescue StandardError
      false
    ensure
      connection&.close
    end
    { ok: !recovered.nil?, statuses: counts, recovery_seconds: (now - burst_end).round(2) }
  end

  def start_operations
    @operator = Thread.new do
      steps = [
        [:rolling_restart, -> { rolling_restart }],
        [:rotate_certificate, -> { rotate_certificate }],
        [:saturate, -> { saturate }],
        [:reexec, -> { reexec }],
        [:rotate_certificate, -> { rotate_certificate }],
      ].reject { |name, _| Array(@options[:skip]).include?(name) }
      @planned = steps.length
      gap = @options[:duration] / (steps.length + 2)
      due = now
      steps.each do |name, step|
        due += gap
        delay = due - now
        sleep delay if delay > 0
        break if @stop

        operation(name, &step)
      end
    end
  end

  # Spinel creates scheduler helpers on demand. Keep the cold measurement
  # and compare idle descriptors after the helpers have handled traffic.
  def warm_binary
    @cold = sample(quiet: true)
    3.times do
      clients = Array.new(16) do
        Thread.new do
          client = h2
          raise "warmup failed" unless h2_get(client, "/big").status == 200
        ensure
          client&.close
        end
      end
      clients.each(&:value)
    end
    raise "warmup connections still active" unless wait_until(10) { metrics["connections_active"] == 1 }
  end

  def drained?(entry)
    return entry[:pool_queued] == 0 unless @options[:reactor]

    entry[:requests_active] == 0 && entry[:fibers_active].to_i > 0 && entry[:fibers_active] == @baseline[:fibers_active]
  end

  def run
    puts "tana soak: #{@options[:duration]} s, #{@options[:workers]} workers, recycle after #{@options[:max_requests]} requests, dir #{@dir}"
    start_server
    sleep 0.5
    warm_binary if @options[:binary]
    @baseline = sample(footprint: true, quiet: true)
    start_log_watcher
    start_clients
    start_sampler
    started = now
    start_operations
    sleep 0.25 while now - started < [@options[:duration] / 12, 2.0].max
    @warm = sample(footprint: true)
    sleep 0.25 while now - started < @options[:duration]
    @stop = true
    @operator.join
    @threads.each { |thread| thread.join(15) }
    @sampler.join
    @watcher.join
    GC.start
    wait_until(15) do
      entry = sample(quiet: true)
      entry[:workers] == @options[:workers] && entry[:workers_reporting] == @options[:workers] &&
        entry[:temp_files].zero? && entry[:connections_active] == 0 && drained?(entry) &&
        entry[:body_buffered_bytes] == 0 && entry[:body_spooled_bytes] == 0
    end
    @final = sample(quiet: true, footprint: true)
    @final[:client_threads] = @threads.count(&:alive?)
    @replacements = File.foreach(@log).count { |line| line.include?("replaced by pid") }
    if @final[:connections_active].to_i > 0 && RUBY_PLATFORM.include?("darwin")
      @final[:sockets] = worker_sockets
      @final[:client_sockets] = IO.popen(["lsof", "-a", "-n", "-P", "-iTCP", "-p", Process.pid.to_s], err: File::NULL, &:read).lines.length - 1
      @final[:remote_owners] = worker_pids.map { |pid| IO.popen(["lsof", "-n", "-P", "-T", "qs", "-a", "-iTCP", "-p", pid.to_s], err: File::NULL, &:read) }
    end
    report
  ensure
    shutdown
  end

  # A slow host can finish the run before a worker reaches the request
  # limit: the rolling restart and the reexec each start new workers.
  def recycle_expected?(counts)
    answered = SHORT.sum { |kind| counts[kind][:ok] + counts[kind][:retried] }
    answered >= @options[:max_requests] * @options[:workers] * 3
  end

  # The highest RSS in the first half of the samples. RSS ramps up for
  # about RSS_RAMP seconds and then keeps the pages it reached, so the
  # growth is measured from here, in a run of 3 ramps or more.
  def steady_rss
    half = @samples.first((@samples.length + 1) / 2)
    [@warm[:rss_kb], *half.map { |entry| entry[:rss_kb] }].max
  end

  def checks
    counts = @tally.counts
    failed = SHORT.sum { |kind| counts[kind][:failed] + counts[kind][:bad_status] }
    refused_outside = @tally.refusals_outside(:saturate)
    peak_rss = @samples.map { |entry| entry[:rss_kb] }.max
    baseline_fds = @baseline[:worker_fds]
    {
      "short requests did not fail" => failed.zero?,
      "short requests answered" => SHORT.sum { |kind| counts[kind][:ok] + counts[kind][:retried] } > 0,
      "no refusals outside saturation" => refused_outside.zero?,
      "websocket echoes completed" => counts[:websocket][:ok] + counts[:websocket][:abrupt] > 0,
      "sse streams completed" => counts[:sse][:ok] > 0,
      "operations succeeded" => @operations.length == @planned && @operations.all? { |op| op[:ok] },
      "temp files removed" => @final[:temp_files].zero?,
      "clients stopped" => @final[:client_threads].zero?,
      "workers reporting" => @final[:workers] == @options[:workers] && @final[:workers_reporting] == @options[:workers],
      "connections closed" => @final[:connections_active] == 0,
      "body queue drained" => @final[:body_buffered_bytes] == 0,
      "body spool drained" => @final[:body_spooled_bytes] == 0,
      (@options[:reactor] ? "reactor drained" : "pool queue drained") => drained?(@final),
      "worker FDs back to baseline" => baseline_fds.size == @options[:workers] && baseline_fds.all?(&:positive?) &&
        @final[:worker_fds].size == @options[:workers] && @final[:worker_fds].all? { |count| count.between?(1, baseline_fds.max + 8) },
      "RSS growth within limit" => @options[:duration] < RSS_RAMP * 3 || @final[:rss_kb] <= steady_rss * @options[:max_rss_growth],
      "workers recycled" => @options[:max_requests].zero? || @replacements > 0 || !recycle_expected?(counts),
    }.tap { |result| @peak_rss = peak_rss }
  end

  def report
    result = checks
    data = {
      options: @options,
      counts: @tally.counts,
      operations: @operations,
      replacements: @replacements,
      cold: @cold,
      baseline: @baseline,
      warm: @warm,
      final: @final,
      peak_rss_kb: @peak_rss,
      steady_rss_kb: steady_rss,
      peak_temp_bytes: @samples.map { |entry| entry[:temp_bytes] }.max,
      peak_body_buffered_bytes: @samples.filter_map { |entry| entry[:body_buffered_bytes] }.max,
      peak_body_spooled_bytes: @samples.filter_map { |entry| entry[:body_spooled_bytes] }.max,
      peak_temp_files: @samples.map { |entry| entry[:temp_files] }.max,
      peak_worker_fds: @samples.flat_map { |entry| entry[:worker_fds] }.max,
      failures: @tally.failures.sort_by { |_, count| -count }.to_h,
      checks: result,
      samples: @samples,
    }
    File.write(@options[:report], JSON.pretty_generate(data)) if @options[:report]
    @tally.counts.each { |kind, outcomes| puts format("  %-12s %s", kind, outcomes.map { |name, count| "#{name}=#{count}" }.join(" ")) }
    @operations.each { |op| puts format("  op %-20s %s %s", op[:name], op[:ok] ? "ok" : "FAILED", op.except(:name, :ok).to_json) }
    puts format("  rss %d KiB, warm %d KiB -> steady %d KiB -> peak %d KiB -> final %d KiB; footprint %s, warm %s -> final %s KiB", @baseline[:rss_kb],
                @warm[:rss_kb], steady_rss, @peak_rss, @final[:rss_kb], @baseline[:footprint_kb].inspect, @warm[:footprint_kb].inspect,
                @final[:footprint_kb].inspect)
    puts format("  worker fds %s -> peak %d -> final %s; temp files peak %d -> final %d", @baseline[:worker_fds].inspect,
                data[:peak_worker_fds].to_i, @final[:worker_fds].inspect, data[:peak_temp_files].to_i, @final[:temp_files])
    result.each { |name, ok| puts format("  %-4s %s", ok ? "ok" : "FAIL", name) }
    @final[:sockets]&.each { |pid, lines| puts "  open sockets of #{pid}: #{lines.length - 1} #{lines.first(4).inspect}" }
    puts "  open sockets of the clients: #{@final[:client_sockets]}" if @final[:client_sockets]
    @final[:remote_owners]&.each { |text| puts text.lines.map { |line| "    #{line}" }.join }
    @tally.failures.sort_by { |_, count| -count }.first(12).each { |detail, count| puts format("  %6d %s", count, detail) }
    @passed = result.values.all?
  end

  def passed?
    @passed
  end

  def shutdown
    @stop = true
    if @options[:pause]
      puts "  pausing #{@options[:pause]} s: supervisor #{supervisor}, port #{@port}"
      sleep @options[:pause]
    end
    pid = supervisor
    if pid && pid > 0
      begin
        Process.kill("TERM", pid) if @options[:binary]
        ctl("stop") if File.exist?(@control)
        stopped = wait_until(15) do
          Process.kill(0, pid)
          false
        rescue Errno::ESRCH
          true
        end
        Process.kill("KILL", pid) unless stopped
      rescue Errno::ESRCH
        nil
      end
    end
    if @options[:keep] || !@passed
      puts "  kept #{@dir}"
    else
      FileUtils.remove_entry(@dir, true)
    end
  end
end

soak = Soak.new(OPTIONS)
soak.run
exit(soak.passed? ? 0 : 1)
