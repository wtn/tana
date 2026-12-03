require "test_helper"
require "tana/server/uploads"
require "tana/testing/transport"

class TestServerUploads < Minitest::Test
  include TanaTest

  BODY = "--b\r\nContent-Disposition: form-data; name=\"title\"\r\n\r\ncafé\r\n" \
    "--b\r\nContent-Disposition: form-data; name=\"upload\"; filename=\"dir/a%22b.bin\"\r\nContent-Type: image/png\r\n\r\n\x89PNG\r\n-bx\xff\r\n" \
    "--b\r\nContent-Disposition: form-data; name=\"empty\"; filename=\"\"\r\nContent-Type: application/octet-stream\r\n\r\n\r\n" \
    "--b\r\nContent-Disposition: form-data; name=\"notes\"; filename=\"n.txt\"\r\n\r\n\r\n--b--\r\n".b.freeze

  def request(body = BODY, chunk = 7)
    chunks = []
    position = 0
    while position < body.bytesize
      chunks << body.byteslice(position, chunk)
      position += chunk
    end
    Tana::Testing.request(Tana::Testing::Transport.new(chunks), "POST", "/", [["content-type", "multipart/form-data; boundary=b"]])
  end

  def setup
    @uploads = Tana::Server::Uploads.new
  end

  def teardown
    @uploads.close
  end

  def test_files
    form = request.form(@uploads)

    assert_equal 1, form.count
    assert_equal "café", form["title"]
    assert_equal 2, @uploads.count
    assert_equal ["upload", "dir/a\"b.bin", "image/png", 10], [@uploads.name(0), @uploads.filename(0), @uploads.content_type(0), @uploads.size(0)]
    assert_equal "\x89PNG\r\n-bx\xff".b, @uploads.file(0).read
    assert_equal ["notes", "n.txt", "", 0], [@uploads.name(1), @uploads.filename(1), @uploads.content_type(1), @uploads.size(1)]
    assert_equal "", @uploads.file(1).read
    assert_equal 0, @uploads.index("upload")
    assert_equal 1, @uploads.index("notes")
    assert_equal(-1, @uploads.index("empty"))
    assert_equal(-1, @uploads.index("title"))
  end

  def test_close_removes_the_files
    request.form(@uploads)
    paths = [@uploads.file(0).path, @uploads.file(1).path]

    assert(paths.all? { |path| File.exist?(path) })
    @uploads.close

    assert(paths.none? { |path| File.exist?(path) })
    assert_equal 0, @uploads.count
    assert_raises(IndexError) { @uploads.file(0) }
  end

  def test_request_close_closes_the_sink
    request = request()
    request.form(@uploads)
    path = @uploads.file(0).path
    request.close

    refute File.exist?(path)
    assert_equal 0, @uploads.count
    request.close
    @uploads.close
  end

  def test_request_close_after_a_form_error
    @uploads = Tana::Server::Uploads.new(64, 9)
    request = request()
    before = Dir.glob(File.join(Dir.tmpdir, "tana-upload*")).length
    assert_rule("MULTIPART-FILE-LENGTH") { request.form(@uploads) }
    request.close

    assert_equal before, Dir.glob(File.join(Dir.tmpdir, "tana-upload*")).length
    next_request = request(BODY.sub("\x89PNG".b, "PNG"))
    next_request.form(@uploads)
    assert_equal 9, @uploads.size(0)
    next_request.close
    assert_equal 0, @uploads.count
  end

  def test_request_close_with_no_sink
    request = Tana::Testing.request(Tana::Testing::Transport.new([]), "GET", "/")
    request.close
    request.form
    request.close
  end

  def test_index_out_of_range
    request.form(@uploads)

    assert_raises(IndexError) { @uploads.name(2) }
    assert_raises(IndexError) { @uploads.size(-1) }
  end

  def test_file_length_limit
    @uploads = Tana::Server::Uploads.new(64, 10)
    request.form(@uploads)

    assert_equal 10, @uploads.size(0)
    @uploads.close
    @uploads = Tana::Server::Uploads.new(64, 9)

    assert_rule("MULTIPART-FILE-LENGTH") { request.form(@uploads) }
  end

  def test_file_count_limit
    @uploads = Tana::Server::Uploads.new(2)
    request.form(@uploads)

    assert_equal 2, @uploads.count
    @uploads.close
    @uploads = Tana::Server::Uploads.new(1)

    assert_rule("MULTIPART-FILES") { request.form(@uploads) }
  end

  def test_close_after_an_error_removes_the_unfinished_file
    @uploads = Tana::Server::Uploads.new(64, 9)
    assert_rule("MULTIPART-FILE-LENGTH") { request.form(@uploads) }
    before = Dir.glob(File.join(Dir.tmpdir, "tana-upload*")).length
    @uploads.close

    assert_equal before - 1, Dir.glob(File.join(Dir.tmpdir, "tana-upload*")).length
  end
end
