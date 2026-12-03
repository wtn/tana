require "test_helper"
require "json"
require "tmpdir"
require "tana/client"

# A Rails app through `tana serve config.ru` and Tana::Rack::Adapter.
# The app runs outside the bundle of Tana, with the installed rails
# gem. Skipped when rails does not load.
class TestRails < Minitest::Test
  include TanaTest

  ROOT = File.expand_path("../..", __dir__)
  # The environment without the bundle of Tana.
  UNBUNDLED = ENV.keys.grep(/\ABUNDLE|\ARUBYOPT\z|\ARUBYLIB\z/).to_h { |name| [name, nil] }.freeze

  def self.rails_version
    @rails_version ||= IO.popen(UNBUNDLED, [RbConfig.ruby, "-e", "require 'rails'; print Rails::VERSION::STRING"], err: File::NULL, &:read)
  end

  def setup
    skip "the rails gem is not installed" if self.class.rails_version.empty?

    @dir = Dir.mktmpdir("tana-rails")
    @socket = File.join(@dir, "tana.sock")
    @log = File.join(@dir, "log")
    command = [RbConfig.ruby, "-I", File.join(ROOT, "lib"), File.join(ROOT, "exe/tana"), "serve", File.join(ROOT, "test/integration/rails/config.ru"), "--unix", @socket]
    command.concat(["--trust-proxy", "unix", "--proxy-header", "x-forwarded-for", "--proxy-scheme"])
    command << "--reactor" if ENV["TANA_TEST_REACTOR"] == "1"
    @pid = Process.spawn(UNBUNDLED, *command, out: [@log, "a"], err: [:child, :out])
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 30
    sleep 0.05 until File.socket?(@socket) || Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
    flunk "the Rails app did not start:\n#{File.read(@log)}" unless File.socket?(@socket)
    @client = Tana::Client.unix(@socket, timeout: 10.0)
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

  def get(path, fields = [])
    @client.request("GET", path, [[":authority", "app.example:8443"]] + fields)
  end

  def test_get_with_params_and_the_request_of_rails
    response = get("/pages/world?q=caf%C3%A9+au+lait", [["x-forwarded-for", "203.0.113.9"], ["x-forwarded-proto", "https"]])

    assert_equal 200, response.status
    assert_equal "text/plain; charset=utf-8", response.fields["content-type"]
    assert_equal(
      "hello world q=café au lait scheme=https ssl=true host=app.example port=8443 ip=203.0.113.9 method=GET protocol=HTTP/2",
      response.body.force_encoding(Encoding::UTF_8),
    )
  end

  def test_client_ip_header_does_not_spoof_remote_ip
    with_xff = get("/pages/world", [["x-forwarded-for", "203.0.113.9"], ["client-ip", "198.51.100.77"]])
    assert_equal 200, with_xff.status
    assert_includes with_xff.body, "ip=203.0.113.9 "

    without_xff = get("/pages/world", [["client-ip", "198.51.100.77"]])
    assert_equal 200, without_xff.status
    refute_includes without_xff.body, "198.51.100.77"
  end

  # rack.url_scheme is the scheme of the cleartext hop.
  def test_scheme_without_a_forwarded_field
    assert_includes get("/pages/x").body, "scheme=http ssl=false host=app.example port=8443"
  end

  def test_urlencoded_form_with_nested_params
    body = "title=caf%C3%A9&tags%5B%5D=a&tags%5B%5D=b&user%5Bname%5D=ann"
    fields = [["content-type", "application/x-www-form-urlencoded"], ["content-length", body.bytesize.to_s]]
    response = @client.request("POST", "/pages", fields, body)

    assert_equal 200, response.status
    assert_equal(
      { "title" => "café", "tags" => ["a", "b"], "user" => "ann", "upload" => nil, "length" => body.bytesize, "media" => "application/x-www-form-urlencoded" },
      JSON.parse(response.body),
    )
  end

  def multipart
    "--b\r\nContent-Disposition: form-data; name=\"title\"\r\n\r\ncafé\r\n" \
      "--b\r\nContent-Disposition: form-data; name=\"upload\"; filename=\"résumé.txt\"\r\nContent-Type: text/plain\r\n\r\n#{"file data" * 400_000}\r\n--b--\r\n".b
  end

  # A 3.6 MB upload with content-length streams through rack.input.
  def test_multipart_upload
    body = multipart
    fields = [["content-type", "multipart/form-data; boundary=b"], ["content-length", body.bytesize.to_s]]
    response = @client.request("POST", "/pages", fields, body)

    assert_equal 200, response.status
    result = JSON.parse(response.body)
    assert_equal ["café", { "name" => "résumé.txt", "type" => "text/plain", "size" => 3_600_000, "head" => "file data" }], result.values_at("title", "upload")
    assert_equal body.bytesize, result["length"]
  end

  # The same upload with no content-length: the adapter reads the body
  # to a Tempfile and sets CONTENT_LENGTH, so Rails reads the form.
  def test_multipart_upload_with_no_content_length
    body = multipart
    response = @client.request("POST", "/pages", [["content-type", "multipart/form-data; boundary=b"]], body)

    assert_equal 200, response.status
    result = JSON.parse(response.body)
    assert_equal ["café", 3_600_000, body.bytesize], [result["title"], result.dig("upload", "size"), result["length"]]
  end

  def test_json_body
    body = '{"page":{"title":"hi","other":1}}'
    response = @client.request("POST", "/json", [["content-type", "application/json"], ["content-length", body.bytesize.to_s]], body)

    assert_equal [200, { "echo" => { "title" => "hi" }, "raw" => body.bytesize }], [response.status, JSON.parse(response.body)]
  end

  # The session cookie and a second cookie: two set-cookie fields, and
  # the cookie field of the next request.
  def test_session_and_cookies
    first = get("/counter")
    cookies = []
    first.fields.each { |name, value| cookies << value.split(";").first if name == "set-cookie" }

    assert_equal "count 1 cookie café", first.body.force_encoding(Encoding::UTF_8)
    # Rails with ActionController::Live returns the plain cookie twice
    # (the same under Rack::MockRequest); each set-cookie value is one
    # field.
    assert_equal ["_tana_session", "plain"], cookies.map { |cookie| cookie.split("=").first }.uniq.sort
    second = get("/counter", cookies.uniq.map { |cookie| ["cookie", cookie] })

    assert_equal "count 2 cookie café", second.body.force_encoding(Encoding::UTF_8)
  end

  def test_live_stream_file_redirect_and_no_content
    assert_equal "chunk 0\nchunk 1\nchunk 2\n", get("/stream").body
    file = get("/file")
    assert_equal [200, File.binread(File.join(ROOT, "test/integration/rails/config.ru"))], [file.status, file.body]
    moved = get("/moved")
    assert_equal [302, "http://app.example:8443/pages/there"], [moved.status, moved.fields["location"]]
    empty = get("/empty")
    assert_equal [204, ""], [empty.status, empty.body]
    head = @client.request("HEAD", "/pages/x", [[":authority", "app.example"]])
    assert_equal [200, ""], [head.status, head.body]
  end

  def test_errors_of_the_app
    assert_equal 500, get("/boom").status
    assert_equal 404, get("/missing").status
    assert_equal 200, get("/pages/after").status
  end
end
