require "test_helper"
require "support/framework_helper"
require "tana/client"
require "digest"
require "json"
require "net/http"

class TestFrameworks < Minitest::Test
  include FrameworkTest

  Result = Data.define(:status, :body, :protocol, :scheme, :cookies)

  FRAMEWORKS.each do |framework|
    %w[threaded reactor].product([false, true]).each do |mode, tls|
      define_method("test_#{framework}_#{mode}_#{tls ? "tls" : "cleartext"}") do
        start_app(framework, mode, tls)
        %i[h1 h2].each do |protocol|
          exercise(protocol, tls ? "https" : "http")
          check_concurrency(protocol)
        end
      end
    end

    %w[threaded reactor].product(%i[h1 h2]).each do |mode, upstream|
      define_method("test_#{framework}_#{mode}_cluster_behind_nginx_#{upstream}") do
        start_app(framework, mode, false, cluster: true)
        backend = @port
        @port = free_port
        start_nginx(@port, <<~CONF)
          location / {
            client_max_body_size 2m;
            proxy_http_version #{upstream == :h1 ? "1.1" : "2"};
            proxy_set_header X-Forwarded-For $remote_addr;
            proxy_set_header X-Forwarded-Proto https;
            proxy_pass http://127.0.0.1:#{backend};
          }
        CONF
        exercise(:h1, "https", upstream: upstream)
      end
    end
  end

  def with_client(protocol)
    if protocol == :h1
      http = Net::HTTP.new("127.0.0.1", @port, nil)
      http.read_timeout = http.open_timeout = 8
      http.max_retries = 0
      if @tls
        http.use_ssl = true
        http.cert_store = @store
      end
      return http.start { |client| yield client }
    end

    io = TCPSocket.new("127.0.0.1", @port)
    io.timeout = 8
    if @tls
      context = OpenSSL::SSL::SSLContext.new
      context.cert_store = @store
      context.verify_mode = OpenSSL::SSL::VERIFY_PEER
      context.verify_hostname = true
      context.alpn_protocols = ["h2"]
      io = OpenSSL::SSL::SSLSocket.new(io, context)
      io.hostname = "localhost"
      io.sync_close = true
      io.connect
      raise "missing h2 ALPN" unless io.alpn_protocol == "h2"
    end
    client = Tana::Client.new(io, timeout: 8)
    client.start
    yield client
  ensure
    io&.close
  end

  def request(client, method, path, fields = {}, body = nil)
    if client.is_a?(Net::HTTP)
      response = client.send_request(method, path, body&.b, fields)
      return Result.new(response.code.to_i, response.body.to_s, response["x-protocol"], response["x-scheme"], response.get_fields("set-cookie") || [])
    end

    headers = [[":scheme", @tls ? "https" : "http"], [":authority", "127.0.0.1:#{@port}"], *fields.to_a]
    response = client.request(method, path, headers, body)
    cookies = []
    response.fields.each { |key, value| cookies << value if key == "set-cookie" }
    Result.new(response.status, response.body, response.fields["x-protocol"], response.fields["x-scheme"], cookies)
  end

  def exercise(protocol, scheme, upstream: protocol)
    with_client(protocol) do |client|
      response = request(client, "GET", "/items/7?q=caf%C3%A9+au+lait", { "x-token" => "abc", "cookie" => "theme=dark" })
      assert_equal 200, response.status, File.read(@log)
      assert_equal [upstream == :h1 ? "HTTP/1.1" : "HTTP/2", scheme], [response.protocol, response.scheme]
      assert_equal ["7", "café au lait", "abc", "dark"], JSON.parse(response.body)
      assert_equal %w[a=1 b=2], response.cookies.map { |value| value.split(";").first }.sort
      head = request(client, "HEAD", "/items/7")
      assert_equal [200, ""], [head.status, head.body]
      assert_equal 404, request(client, "GET", "/missing").status

      json = { "content-type" => "application/json" }
      assert_equal 422, request(client, "POST", "/items", json, "{}").status
      title = "résumé" * 20_000
      result = request(client, "POST", "/items", json, JSON.generate(title: title))
      assert_equal 201, result.status, File.read(@log)
      assert_equal [title.bytesize, "résumé"], JSON.parse(result.body)
      form = { "content-type" => "application/x-www-form-urlencoded" }
      result = request(client, "POST", "/items", form, "title=hello+world")
      assert_equal 201, result.status, File.read(@log)
      assert_equal [11, "hello "], JSON.parse(result.body)
      check_upload(client)
      streamed = request(client, "GET", "/stream")
      assert_equal 200, streamed.status, File.read(@log)
      assert_equal "first\n" + ("middle\n" * 10_000) + "last\n", streamed.body
      check_finished(200)
      assert_equal 500, request(client, "GET", "/error").status
      assert_equal 200, request(client, "GET", "/items/8").status
    end
  end

  def check_upload(client)
    data = "\x00\xfffile".b * 200_000
    body = +"--tana\r\nContent-Disposition: form-data; name=\"file\"; filename=\"data.bin\"\r\n"
    body << "Content-Type: application/octet-stream\r\n\r\n" << data << "\r\n--tana--\r\n"
    fields = { "content-type" => "multipart/form-data; boundary=tana" }
    result = request(client, "POST", "/uploads", fields, body)
    assert_equal 201, result.status, File.read(@log)
    assert_equal ["data.bin", data.bytesize, Digest::SHA256.hexdigest(data)], JSON.parse(result.body)

    check_finished(201)
    # Hanami wraps non-rewindable inputs. Rack 3.2.9 leaves the file until GC.
    if @framework == "hanami" && !@cluster
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 2
      loop do
        assert_equal 204, request(client, "GET", "/collect").status
        break if Dir.empty?(@spool) || Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline

        sleep 0.05
      end
      assert_empty Dir.children(@spool)
    end
  end

  def check_finished(status)
    marker = File.join(@dir, "finished")
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 5
    until File.size?(marker) && Dir.glob("{tana-rack-input,RackMultipart}*", base: @spool).empty?
      flunk "unfinished response #{Dir.children(@spool)}\n#{File.read(@log)}" if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
      sleep 0.01
    end
    assert_equal "closed #{status}", File.read(marker)
    File.delete(marker)
  end

  def check_concurrency(protocol)
    clients = Array.new(4) do |id|
      Thread.new do
        with_client(protocol) do |client|
          Array.new(3) do |i|
            token = "#{id}-#{i}"
            result = request(client, "GET", "/items/#{id}?q=#{i}", { "x-token" => token, "cookie" => "theme=#{token}" })
            JSON.parse(result.body)
          end
        end
      end
    end
    clients.each_with_index do |thread, id|
      expected = Array.new(3) { |i| [id.to_s, i.to_s, "#{id}-#{i}", "#{id}-#{i}"] }
      assert_equal expected, thread.value
    end
  ensure
    clients&.each(&:join)
  end
end
