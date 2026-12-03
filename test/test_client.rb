require "test_helper"
require "tana/client"

class TestClient < Minitest::Test
  include TanaTest

  Frame = Tana::HTTP2::Frame

  # A scripted HTTP/2 server on one end of a socket pair.
  class Server
    attr_reader :requests, :frames

    def initialize(io, settings: {}, &respond)
      @io = io
      @io.timeout = 5
      @settings = settings
      @respond = respond
      @encoder = Tana::HTTP2::HPACK::Encoder.new
      @decoder = Tana::HTTP2::HPACK::Decoder.new
      @requests = []
      @frames = []
      @bodies = {}
      @thread = Thread.new { run }
    end

    def join
      @thread.join(5) or raise "the server thread did not end"
      @thread.value
    end

    def headers(stream_id, pairs, end_stream, max_frame_size = 16_384)
      block = "".b
      @encoder.start(block)
      pairs.each { |name, value| @encoder.field(block, name, value) }
      out = "".b
      Frame.write_headers(out, stream_id, block, end_stream, max_frame_size)
      @io.write(out)
    end

    def data(stream_id, bytes, end_stream)
      out = "".b
      Frame.write_data(out, stream_id, bytes, 0, bytes.bytesize, end_stream)
      @io.write(out)
    end

    def frame(type, flags, stream_id, payload)
      out = "".b
      Frame.write_header(out, payload.bytesize, type, flags, stream_id)
      @io.write(out << payload.b)
    end

    private

    def run
      raise "bad preface" unless @io.read(24) == Frame::PREFACE

      out = "".b
      Frame.write_settings(out, @settings.length)
      @settings.each { |id, value| Frame.write_setting(out, id, value) }
      @io.write(out)
      block = "".b
      while (header = @io.read(9))
        length = Frame.length(header, 0)
        type = Frame.type(header, 0)
        flags = Frame.flags(header, 0)
        stream_id = Frame.stream_id(header, 0)
        payload = length == 0 ? "".b : @io.read(length)
        @frames << [type, flags, stream_id, payload]
        case type
        when Frame::SETTINGS
          frame(Frame::SETTINGS, Frame::FLAG_ACK, 0, "") if flags & Frame::FLAG_ACK == 0
        when Frame::HEADERS, Frame::CONTINUATION
          block << payload
          next if flags & Frame::FLAG_END_HEADERS == 0

          fields = Tana::HTTP2::HPACK::Block.new
          @decoder.decode(block, 0, block.bytesize, fields)
          block = "".b
          @requests << Array.new(fields.count) { |i| [fields.name(i), fields.value(i)] }
          @bodies[stream_id] = "".b
          @respond.call(self, stream_id, @requests.last, nil) if @frames.find { |f| f[0] == Frame::HEADERS && f[2] == stream_id }[1] & Frame::FLAG_END_STREAM != 0
        when Frame::DATA
          @bodies[stream_id] << payload
          frame(Frame::WINDOW_UPDATE, 0, 0, [payload.bytesize].pack("N")) unless payload.empty?
          if flags & Frame::FLAG_END_STREAM != 0
            @respond.call(self, stream_id, @requests.last, @bodies[stream_id])
          elsif !payload.empty?
            frame(Frame::WINDOW_UPDATE, 0, stream_id, [payload.bytesize].pack("N"))
          end
        end
      end
      nil
    rescue EOFError, Errno::ECONNRESET, Errno::EPIPE, IOError
      nil
    ensure
      @io.close unless @io.closed?
    end
  end

  def connect(settings: {}, &respond)
    near, far = UNIXSocket.pair
    @server = Server.new(far, settings: settings, &respond)
    @client = Tana::Client.new(near, timeout: 5.0)
    @client.start
    @client
  end

  def teardown
    @client&.close
    @server&.join
  end

  def test_get
    client = connect do |server, stream_id, _request, _body|
      server.headers(stream_id, [[":status", "200"], ["content-type", "text/plain"]], false)
      server.data(stream_id, "hello ", false)
      server.data(stream_id, "world", true)
    end
    response = client.request("GET", "/a?b=1", [["accept", "*/*"]])

    assert_equal 200, response.status
    assert_equal "text/plain", response.fields["content-type"]
    assert_equal "hello world", response.body
    assert_equal(-1, response.reset_code)
    assert_equal(
      [[":method", "GET"], [":scheme", "http"], [":authority", "localhost"], [":path", "/a?b=1"], ["accept", "*/*"]],
      @server.requests[0],
    )
  end

  def test_scheme_and_authority_can_be_replaced
    client = connect { |server, stream_id| server.headers(stream_id, [[":status", "204"]], true) }
    response = client.request("GET", "/", [[":authority", "example.com:8080"], [":scheme", "https"], ["x-a", "b"]])

    assert_equal 204, response.status
    assert_equal "", response.body
    assert_equal(
      [[":method", "GET"], [":scheme", "https"], [":authority", "example.com:8080"], [":path", "/"], ["x-a", "b"]],
      @server.requests[0],
    )
  end

  def test_requests_use_odd_stream_ids_and_one_hpack_context
    client = connect { |server, stream_id| server.headers(stream_id, [[":status", "200"], ["x-stream", stream_id.to_s]], true) }

    assert_equal "1", client.request("GET", "/", [["x-a", "b"]]).fields["x-stream"]
    assert_equal "3", client.request("GET", "/", [["x-a", "b"]]).fields["x-stream"]
    assert_equal "5", client.request("GET", "/", [["x-a", "b"]]).fields["x-stream"]
    assert_equal @server.requests[0], @server.requests[2]
    header_frames = @server.frames.select { |frame| frame[0] == Frame::HEADERS }
    assert_operator header_frames[2][3].bytesize, :<, header_frames[0][3].bytesize
  end

  def test_post_within_the_windows_of_the_server
    body = "x" * 200_000
    settings = { Frame::SETTINGS_INITIAL_WINDOW_SIZE => 30_000, Frame::SETTINGS_MAX_FRAME_SIZE => 20_000 }
    client = connect(settings: settings) do |server, stream_id, _request, received|
      server.headers(stream_id, [[":status", "200"]], false)
      server.data(stream_id, received.bytesize.to_s, true)
    end
    response = client.request("POST", "/upload", [["content-length", body.bytesize.to_s]], body)

    assert_equal "200000", response.body
    assert_equal 30_000, client.settings[Frame::SETTINGS_INITIAL_WINDOW_SIZE]
    sizes = @server.frames.select { |frame| frame[0] == Frame::DATA }.map { |frame| frame[3].bytesize }
    assert_equal 200_000, sizes.sum
    assert_operator sizes.max, :<=, 20_000
  end

  def test_post_of_an_empty_body
    client = connect do |server, stream_id, _request, received|
      server.headers(stream_id, [[":status", "200"], ["x-received", received.bytesize.to_s]], true)
    end

    assert_equal "0", client.request("POST", "/", [], "").fields["x-received"]
  end

  def test_informational_response_continuation_and_trailers
    cookie = "c" * 40_000
    client = connect do |server, stream_id|
      server.headers(stream_id, [[":status", "103"], ["link", "</a.css>; rel=preload"]], false)
      server.headers(stream_id, [[":status", "200"], ["set-cookie", cookie]], false)
      server.data(stream_id, "body", false)
      server.headers(stream_id, [["grpc-status", "0"]], true)
    end
    response = client.request("GET", "/")

    assert_equal 200, response.status
    assert_equal cookie, response.fields["set-cookie"]
    assert_nil response.fields["link"]
    assert_equal "body", response.body
    assert_equal "0", response.trailers["grpc-status"]
  end

  def test_reset_stream
    client = connect { |server, stream_id| server.frame(Frame::RST_STREAM, 0, stream_id, [Frame::REFUSED_STREAM].pack("N")) }
    response = client.request("GET", "/")

    assert_equal Frame::REFUSED_STREAM, response.reset_code
    assert_equal 0, response.status
  end

  def test_goaway_ends_a_request_above_the_last_stream_id
    client = connect { |server, _stream_id| server.frame(Frame::GOAWAY, 0, 0, [0, Frame::PROTOCOL_ERROR].pack("NN") + "why") }
    response = client.request("GET", "/")

    assert_equal 0, response.status
    assert_equal Frame::PROTOCOL_ERROR, client.goaway_code
    assert_equal 0, client.goaway_last_stream_id
  end

  def test_ping_is_acknowledged
    client = connect do |server, stream_id|
      server.frame(Frame::PING, 0, 0, "12345678")
      server.headers(stream_id, [[":status", "200"]], true)
    end
    client.request("GET", "/")
    client.close
    @server.join

    assert_includes @server.frames, [Frame::PING, Frame::FLAG_ACK, 0, "12345678".b]
    assert_includes @server.frames, [Frame::SETTINGS, Frame::FLAG_ACK, 0, "".b]
  end

  def test_single_frames
    client = connect { |server, stream_id| server.headers(stream_id, [[":status", "200"]], true) }
    client.send_headers(1, [[":method", "POST"], [":scheme", "http"], [":path", "/"]], false)
    client.send_data(1, "ab", false)
    client.send_frame(Frame::DATA, Frame::FLAG_END_STREAM | Frame::FLAG_PADDED, 1, "\x02cd\0\0")
    types = []
    until types.include?(Frame::HEADERS)
      types << client.read_frame
      client.handle
    end

    assert_equal 1, client.frame_stream_id
    assert_equal Frame::FLAG_END_HEADERS | Frame::FLAG_END_STREAM, client.frame_flags
    assert_equal "\x88".b, client.frame_payload
    client.close
    @server.join
    assert_equal [[Frame::DATA, 0, 1, "ab".b], [Frame::DATA, 9, 1, "\x02cd\0\0".b]], @server.frames.select { |f| f[0] == Frame::DATA }
  end

  def test_read_frame_returns_minus_1_at_the_end_of_the_connection
    client = connect { |server, stream_id| server.headers(stream_id, [[":status", "200"]], true) }
    @server.instance_variable_get(:@io).close

    assert_operator client.read_to_close, :<=, 1
    assert_equal(-1, client.read_frame)
    assert_equal(-1, client.frame_type)
  end
end
