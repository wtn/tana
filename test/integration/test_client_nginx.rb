require "test_helper"
require "tmpdir"
require "tana/client"

# The test client against nginx as an HTTP/2 server, on a cleartext
# UNIX socket with prior knowledge. Skipped where nginx is not installed.
class TestClientNginx < Minitest::Test
  include TanaTest

  NGINX = ENV.fetch("NGINX", "nginx")

  def setup
    skip "nginx is not installed" unless system(NGINX, "-v", out: File::NULL, err: File::NULL)

    @dir = Dir.mktmpdir("tana-nginx")
    @socket = File.join(@dir, "nginx.sock")
    File.write(File.join(@dir, "nginx.conf"), <<~CONF)
      daemon off;
      worker_processes 1;
      pid nginx.pid;
      error_log stderr crit;
      events { worker_connections 64; }
      http {
        access_log off;
        client_body_temp_path client_body;
        proxy_temp_path proxy;
        fastcgi_temp_path fastcgi;
        uwsgi_temp_path uwsgi;
        scgi_temp_path scgi;
        large_client_header_buffers 4 64k;
        server {
          listen unix:#{@socket};
          http2 on;
          location / {
            add_header x-uri $request_uri;
            add_header x-cookie $http_cookie;
            return 200 "hello from nginx\\n";
          }
        }
      }
    CONF
    @pid = Process.spawn(NGINX, "-p", @dir, "-c", "nginx.conf", out: File::NULL, err: File::NULL)
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 5
    sleep 0.02 until File.socket?(@socket) || Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
    @client = Tana::Client.unix(@socket)
    @client.start
  end

  def teardown
    @client&.close
    if @pid
      Process.kill("TERM", @pid)
      Process.wait(@pid)
    end
    FileUtils.remove_entry(@dir) if @dir
  end

  def test_get
    response = @client.request("GET", "/a/b?c=1", [["accept", "*/*"]])

    assert_equal 200, response.status
    assert_equal "hello from nginx\n", response.body
    assert_equal "/a/b?c=1", response.fields["x-uri"]
    assert_equal "17", response.fields["content-length"]
    assert_match(%r{\Anginx/}, response.fields["server"])
    response.fields.check
  end

  def test_requests_on_one_connection
    5.times do |i|
      response = @client.request("GET", "/n/#{i}", [["cookie", "a=#{i}"], ["cookie", "b=2"]])

      assert_equal 200, response.status
      assert_equal "/n/#{i}", response.fields["x-uri"]
      assert_equal "a=#{i}; b=2", response.fields["x-cookie"]
    end
  end

  def test_post_with_a_body
    body = "x" * 100_000
    response = @client.request("POST", "/upload", [["content-length", body.bytesize.to_s]], body)

    assert_equal 200, response.status
    assert_equal "hello from nginx\n", response.body
  end

  def test_a_field_block_in_continuation_frames
    cookie = "big=" + ("c" * 30_000)
    response = @client.request("GET", "/", [["cookie", cookie]])

    assert_equal 200, response.status
    assert_equal cookie, response.fields["x-cookie"]
  end

  def test_settings_of_nginx
    assert_operator @client.settings.fetch(Tana::HTTP2::Frame::SETTINGS_MAX_CONCURRENT_STREAMS), :>, 0
    assert_operator @client.settings.fetch(Tana::HTTP2::Frame::SETTINGS_INITIAL_WINDOW_SIZE), :>, 0
  end

  # RFC 9113 8.2.2: nginx resets a stream whose request has a
  # connection-specific field.
  def test_a_malformed_request_is_refused
    response = @client.request("GET", "/", [["connection", "keep-alive"]])

    refute_equal 200, response.status
  end
end
