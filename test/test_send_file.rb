require "timeout"
require "test_helper"
require "tmpdir"
require "tana/request"
require "tana/response"
require "tana/send_file"

class TestSendFile < Minitest::Test
  include TanaTest

  class RecordingTransport < Tana::Transport
    attr_reader :status, :fields, :chunks, :ended

    def initialize
      @status = nil
      @fields = nil
      @chunks = []
      @ended = false
    end

    def send_head(status, fields, end_stream)
      @status = status
      @fields = fields
      @ended = true if end_stream
    end

    def send_data(bytes, end_stream)
      @chunks << bytes.dup unless bytes.empty?
      @ended = true if end_stream
    end

    def send_response(status, fields, body)
      @status = status
      @fields = fields
      @chunks << body.dup unless body.empty?
      @ended = true
    end

    def body
      @chunks.join
    end
  end

  def setup
    @dir = Dir.mktmpdir("tana-sendfile")
    @file = File.join(@dir, "hello.txt")
    File.binwrite(@file, "0123456789abcdefghij")
  end

  def teardown
    FileUtils.remove_entry(@dir) if @dir && Dir.exist?(@dir)
  end

  def make_request(method = "GET", headers = {})
    block = Tana::HTTP2::HPACK::Block.new
    block.add_known(Tana::HTTP2::FieldName::METHOD, method)
    block.add_known(Tana::HTTP2::FieldName::PATH, "/file")
    fields = Tana::Fields.new(block)
    headers.each { |k, v| fields.add(k, v) }
    Tana::Request.new(fields, Tana::Body.new(RecordingTransport.new, 0))
  end

  def serve(headers = {}, method: "GET", etag: nil, filename: nil)
    transport = RecordingTransport.new
    response = Tana::Response.new(transport, method == "HEAD")
    response["etag"] = etag if etag
    response.send_file(@file, request: make_request(method, headers), filename: filename)
    transport
  end

  def test_long_entity_tag_lists_do_not_match
    etag = "\"v1\""
    assert_equal 304, serve({ "if-none-match" => "\"v0\", #{etag}" }, etag: etag).status
    long = ("\"v0\"," * 300) + etag
    assert_equal 200, serve({ "if-none-match" => long }, etag: etag).status
    assert_equal 412, serve({ "if-match" => long }, etag: etag).status
  end

  def test_range_requires_get_and_a_strong_validator
    head = serve({ "range" => "bytes=0-2" }, method: "HEAD")
    assert_equal 200, head.status
    assert_equal "20", head.fields["content-length"]
    assert_empty head.body
    date = serve.fields["last-modified"]
    assert_equal 200, serve({ "range" => "bytes=0-2", "if-range" => date }).status
    assert_equal 200, serve({ "if-modified-since" => "Fri, 31 Feb 2090 00:00:00 GMT" }).status
  end

  def test_file_preconditions
    stale = "Sun, 06 Nov 1994 08:49:37 GMT"
    assert_equal 412, serve({ "if-unmodified-since" => stale }).status
    assert_equal 412, serve({ "if-match" => serve.fields["etag"] }).status
    assert_equal 412, serve({ "if-match" => '"old"', "if-none-match" => "*" }).status
    assert_equal 200, serve({ "if-match" => "*", "if-unmodified-since" => stale }).status
    assert_equal 200, serve({ "if-match" => '"old", "new"' }, etag: '"new"').status
    assert_equal 412, serve({ "if-match" => 'W/"new"' }, etag: '"new"').status
  end

  def test_utf8_filename
    value = serve(filename: "café file.txt").fields["content-disposition"]
    assert_predicate value, :ascii_only?
    assert_includes value, "filename*=UTF-8''caf%C3%A9%20file.txt"
  end

  def test_refuses_special_files_before_sending_headers
    response = Tana::Response.new(RecordingTransport.new, false)
    link = File.join(@dir, "link")
    File.symlink(@file, link)
    assert_rule("SENDFILE-NOT-FILE") { response.send_file(link) }
    fifo = File.join(@dir, "fifo")
    File.mkfifo(fifo)
    Timeout.timeout(1) { assert_rule("SENDFILE-NOT-FILE") { response.send_file(fifo) } }
    refute response.head_sent?
  end

  def test_root_restricts_file_access
    root = File.join(@dir, "public")
    Dir.mkdir(root)
    File.symlink(@dir, File.join(root, "escape"))
    File.binwrite(File.join(root, "safe.txt"), "safe")
    transport = RecordingTransport.new
    response = Tana::Response.new(transport, false)
    ["../hello.txt", @file, "escape/hello.txt"].each do |path|
      assert_rule("SENDFILE-NOT-FILE") { response.send_file(path, root: root) }
    end
    response.send_file("safe.txt", root: root)
    assert_equal "safe", transport.body
  end

  def test_full_file_delivery_mime_etag_and_disposition
    transport = RecordingTransport.new
    response = Tana::Response.new(transport, false)
    response.send_file(@file, request: make_request, disposition: "attachment", filename: "my \"file\"\\1.txt")

    assert_equal 200, transport.status
    assert_equal "text/plain; charset=utf-8", transport.fields["content-type"]
    assert_equal "20", transport.fields["content-length"]
    assert_equal "bytes", transport.fields["accept-ranges"]
    refute_nil transport.fields["etag"]
    refute_nil transport.fields["last-modified"]
    assert_equal "attachment; filename=\"my \\\"file\\\"\\\\1.txt\"", transport.fields["content-disposition"]
    assert_equal "0123456789abcdefghij", transport.body
    assert transport.ended
  end

  def test_large_file_streams_in_bounded_chunks
    big = File.join(@dir, "big.bin")
    payload = ("A".."Z").to_a.join * 1000
    File.binwrite(big, payload)

    transport = RecordingTransport.new
    response = Tana::Response.new(transport, false)
    response.send_file(big, request: make_request, chunk_size: 4096)

    assert_equal 200, transport.status
    assert_equal "application/octet-stream", transport.fields["content-type"]
    assert_equal payload.bytesize.to_s, transport.fields["content-length"]
    assert_operator transport.chunks.size, :>, 5
    assert_equal payload, transport.body
  end

  def test_head_and_empty_file
    transport = RecordingTransport.new
    response = Tana::Response.new(transport, true)
    response.send_file(@file, request: make_request("HEAD"))
    assert_equal 200, transport.status
    assert_equal "20", transport.fields["content-length"]
    assert_equal "", transport.body

    empty = File.join(@dir, "empty.json")
    File.binwrite(empty, "")
    t2 = RecordingTransport.new
    r2 = Tana::Response.new(t2, false)
    r2.send_file(empty, request: make_request)
    assert_equal 200, t2.status
    assert_equal "application/json; charset=utf-8", t2.fields["content-type"]
    assert_equal "0", t2.fields["content-length"]
    assert_equal "", t2.body
  end

  def test_conditional_get_if_none_match_and_if_modified_since
    t0 = RecordingTransport.new
    Tana::Response.new(t0, false).send_file(@file, request: make_request)
    etag = t0.fields["etag"]
    last_mod = t0.fields["last-modified"]

    # Exact ETag match
    t1 = RecordingTransport.new
    Tana::Response.new(t1, false).send_file(@file, request: make_request("GET", "if-none-match" => etag))
    assert_equal 304, t1.status
    assert_equal "", t1.body

    # Weak ETag list match
    t2 = RecordingTransport.new
    Tana::Response.new(t2, false).send_file(@file, request: make_request("GET", "if-none-match" => "\"other\", #{etag}"))
    assert_equal 304, t2.status

    # Wildcard match
    t3 = RecordingTransport.new
    Tana::Response.new(t3, false).send_file(@file, request: make_request("GET", "if-none-match" => "*"))
    assert_equal 304, t3.status

    # Non-matching If-None-Match overrides matching If-Modified-Since (RFC 9110 13.1.3)
    t4 = RecordingTransport.new
    Tana::Response.new(t4, false).send_file(
      @file,
      request: make_request("GET", "if-none-match" => "\"nope\"", "if-modified-since" => last_mod),
    )
    assert_equal 200, t4.status

    # If-Modified-Since match
    t5 = RecordingTransport.new
    Tana::Response.new(t5, false).send_file(@file, request: make_request("GET", "if-modified-since" => last_mod))
    assert_equal 304, t5.status

    # Older If-Modified-Since returns 200
    t6 = RecordingTransport.new
    Tana::Response.new(t6, false).send_file(@file, request: make_request("GET", "if-modified-since" => "Sun, 06 Nov 1994 08:49:37 GMT"))
    assert_equal 200, t6.status
  end

  def test_byte_ranges_if_range_and_416
    t0 = RecordingTransport.new
    Tana::Response.new(t0, false).send_file(@file, request: make_request)
    etag = t0.fields["etag"]

    # Closed range
    t1 = RecordingTransport.new
    Tana::Response.new(t1, false).send_file(@file, request: make_request("GET", "range" => "bytes=0-4"))
    assert_equal 206, t1.status
    assert_equal "bytes 0-4/20", t1.fields["content-range"]
    assert_equal "5", t1.fields["content-length"]
    assert_equal "01234", t1.body

    # Open-ended range with streaming chunk size
    t2 = RecordingTransport.new
    Tana::Response.new(t2, false).send_file(@file, request: make_request("GET", "range" => "bytes=10-"), chunk_size: 4)
    assert_equal 206, t2.status
    assert_equal "bytes 10-19/20", t2.fields["content-range"]
    assert_equal "abcdefghij", t2.body

    # Suffix range
    t3 = RecordingTransport.new
    Tana::Response.new(t3, false).send_file(@file, request: make_request("GET", "range" => "bytes=-4"))
    assert_equal 206, t3.status
    assert_equal "bytes 16-19/20", t3.fields["content-range"]
    assert_equal "ghij", t3.body

    weak = RecordingTransport.new
    Tana::Response.new(weak, false).send_file(@file, request: make_request("GET", "range" => "bytes=0-3", "if-range" => etag))
    assert_equal 200, weak.status
    assert etag.start_with?("W/")

    etag = '"version-1"'
    t4 = RecordingTransport.new
    response = Tana::Response.new(t4, false)
    response["etag"] = etag
    response.send_file(@file, request: make_request("GET", "range" => "bytes=0-3", "if-range" => etag))
    assert_equal 206, t4.status
    assert_equal "0123", t4.body

    t5 = RecordingTransport.new
    Tana::Response.new(t5, false).send_file(@file, request: make_request("GET", "range" => "bytes=0-3", "if-range" => "\"stale\""))
    assert_equal 200, t5.status
    assert_equal "0123456789abcdefghij", t5.body

    # Unsatisfiable range -> 416
    t6 = RecordingTransport.new
    Tana::Response.new(t6, false).send_file(@file, request: make_request("GET", "range" => "bytes=100-200"))
    assert_equal 416, t6.status
    assert_equal "bytes */20", t6.fields["content-range"]
    assert_equal "", t6.body

    t7 = RecordingTransport.new
    Tana::Response.new(t7, false).send_file(@file, request: make_request("GET", "range" => "bytes=bad"))
    assert_equal 400, t7.status
    assert_empty t7.body

    t8 = RecordingTransport.new
    Tana::Response.new(t8, false).send_file(@file, request: make_request("GET", "range" => "bytes=abc-def"))
    assert_equal 400, t8.status
    assert_empty t8.body
  end

  def test_equal_size_rewrite_within_one_second
    time = Time.at(1_700_000_000)
    File.utime(time, time, @file)
    before = RecordingTransport.new
    Tana::Response.new(before, false).send_file(@file, request: make_request)
    File.binwrite(@file, "x" * 20)
    File.utime(time, time + 0.5, @file)
    after = RecordingTransport.new
    request = make_request("GET", "if-none-match" => before.fields["etag"])
    Tana::Response.new(after, false).send_file(@file, request: request)
    assert_equal 200, after.status
    refute_equal before.fields["etag"], after.fields["etag"]
    assert_equal "x" * 20, after.body
  end

  def test_errors_on_directory_and_after_head_sent
    t1 = RecordingTransport.new
    assert_rule("SENDFILE-NOT-FILE") { Tana::Response.new(t1, false).send_file(@dir) }

    t2 = RecordingTransport.new
    r2 = Tana::Response.new(t2, false)
    r2.write("x")
    assert_rule("RESPONSE-HEAD-SENT") { r2.send_file(@file) }
  end

  def test_format_disposition_rejects_non_token_disposition
    assert_raises(Tana::Error, "format_disposition accepted non-token disposition injection") do
      Tana::SendFile.format_disposition("inline; injected=1", "report.pdf")
    end
  end
end
