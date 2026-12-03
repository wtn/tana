require "test_helper"
require "socket"
require "tempfile"
require "tana/server/http1"

class TestFileTransfer < Minitest::Test
  include TanaTest

  def setup
    @reader, @writer = UNIXSocket.pair
    @reader.timeout = 2
    @server = server = Tana::Server.new(nil)
    connection = Tana::Server::HTTP1::Connection.new(server, nil, @writer, "", "http", "")
    @transport = Tana::Server::HTTP1::Transport.new(connection, @writer, server, +"", +"")
    raw = "GET / HTTP/1.1\r\nHost: x\r\n\r\n"
    parser = Tana::HTTP1::Request.new
    fields = parser.parse_fields(raw, raw.bytesize, "http", 8192, "")
    @transport.prepare(fields, parser, 1)
    assert @transport.keep_alive?
    @response = Tana::Response.new(@transport, false)
  end

  def teardown
    @reader.close
    @writer.close
  end

  def test_short_copy_disables_keep_alive
    File.open(__FILE__, "rb") do |file|
      @response["content-length"] = "10"
      error = assert_rule("STREAM-CANCELLED") { @response.send_file_body(file, file.size - 3, 10) }
      assert_match(/truncated/, error.message)
      refute @transport.keep_alive?
      @writer.close
      assert_equal File.binread(__FILE__).byteslice(-3, 3), @reader.read.split("\r\n\r\n", 2).last
    end
  end

  def test_interrupted_copy_disables_keep_alive
    File.open(__FILE__, "rb") do |file|
      file.close
      @response["content-length"] = "10"
      assert_rule("STREAM-CANCELLED") { @response.send_file_body(file, 0, 10) }
      refute @transport.keep_alive?
    end
  end

  def test_stalled_reader_times_out
    @writer.setsockopt(Socket::SOL_SOCKET, Socket::SO_SNDBUF, 8_192)
    @server.config.write_timeout = 0.1
    Tempfile.create("tana-stall") do |file|
      file.binmode
      file.write("x" * 2_000_000)
      file.flush
      @response["content-length"] = "2000000"
      thread = Thread.new { assert_rule("TIMEOUT-WRITE") { @response.send_file_body(file, 0, 2_000_000) } }
      assert thread.join(2), "the file transfer ignored write_timeout"
    ensure
      thread&.kill
      thread&.join
    end
    refute @transport.keep_alive?
    assert_equal 1, @server.counters.event("timeout.write")
  end

  def test_declined_copy_falls_back_to_a_single_ranged_response
    attempts = []
    @transport.define_singleton_method(:send_file_stream) do |_status, _fields, _file, offset, length|
      attempts << [offset, length]
      false
    end
    raw = "GET / HTTP/1.1\r\nHost: x\r\nRange: bytes=9-16\r\n\r\n"
    fields = Tana::HTTP1::Request.new.parse_fields(raw, raw.bytesize, "http", 8192, "")
    request = Tana::Request.new(fields, Tana::Body.new(@transport, 0))
    @response.send_file(__FILE__, request: request, chunk_size: 3)
    assert_equal [[9, 8]], attempts
    assert @transport.keep_alive?
    @writer.close
    head, body = @reader.read.split("\r\n\r\n", 2)
    assert_match(/\AHTTP\/1.1 206 /, head)
    assert_equal File.binread(__FILE__, 8, 9), body
  end

  def test_send_file_body_enforces_check_response
    File.open(__FILE__, "rb") do |file|
      @response["transfer-encoding"] = "chunked"
      assert_rule("RESPONSE-CONNECTION-FIELD") { @response.send_file_body(file, 0, 5) }
      refute @response.head_sent?
    end
  end
end
