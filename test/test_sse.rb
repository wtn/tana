require "test_helper"
require "tana/request"
require "tana/response"
require "tana/sse"

class TestSSE < Minitest::Test
  include TanaTest

  class RecordingTransport < Tana::Transport
    attr_reader :status, :fields, :chunks, :ended

    def initialize
      @status = nil
      @fields = nil
      @chunks = []
      @ended = false
      @cancelled = false
    end

    def cancel!
      @cancelled = true
    end

    def cancelled?
      @cancelled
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
  end

  def make_response
    transport = RecordingTransport.new
    [transport, Tana::Response.new(transport, false)]
  end

  def test_binary_data_with_utf8_fields
    transport, response = make_response
    response.sse do |sse|
      sse.event("été".b, event: "café", id: "日")
      assert_rule("SSE-FIELD") { sse.event("\xff".b) }
      assert_rule("SSE-FIELD") { sse.comment("\xff".b) }
    end
    assert_equal ["event: café\nid: 日\ndata: été\n\n".b], transport.chunks
  end

  def test_sse_headers_events_comments_and_block_close
    transport, response = make_response
    response["x-custom"] = "1"

    returned = response.sse do |sse|
      assert response.head_sent?
      assert_equal 200, transport.status
      assert_equal "text/event-stream; charset=utf-8", transport.fields["content-type"]
      assert_equal "no-cache", transport.fields["cache-control"]
      assert_equal "no", transport.fields["x-accel-buffering"]
      assert_equal "1", transport.fields["x-custom"]

      sse.comment("heartbeat")
      sse.comment
      sse.retry(3000)
      sse.event("hello")
      sse.event("line1\nline2\r\nline3\rline4", event: "update", id: "42", retry_ms: 1500)
      sse.event("")
      sse.event("end\n")
      refute sse.cancelled?
      transport.cancel!
      assert sse.cancelled?
    end

    assert_kind_of Tana::SSE, returned
    assert returned.closed?
    assert transport.ended
    assert_equal(
      [
        ": heartbeat\n",
        ":\n",
        "retry: 3000\n\n",
        "data: hello\n\n",
        "event: update\nid: 42\nretry: 1500\ndata: line1\ndata: line2\ndata: line3\ndata: line4\n\n",
        "data: \n\n",
        "data: end\ndata: \n\n",
      ],
      transport.chunks,
    )
  end

  def test_sse_preserves_caller_headers_and_validates_inputs
    transport, response = make_response
    response["cache-control"] = "no-store"
    sse = response.sse
    assert_equal "no-store", transport.fields["cache-control"]

    assert_rule("SSE-FIELD") { sse.event("x", event: "bad\nname") }
    assert_rule("SSE-FIELD") { sse.event("x", id: "bad\rname") }
    assert_rule("SSE-FIELD") { sse.event("x", id: "bad\x00id") }
    assert_rule("SSE-RETRY") { sse.event("x", retry_ms: -1) }
    assert_rule("SSE-RETRY") { sse.retry(-5) }

    sse.close
    assert_rule("SSE-CLOSED") { sse.event("late") }
  end

  def test_sse_rejects_after_head_sent
    _, response = make_response
    response.write("hi")
    assert_rule("RESPONSE-HEAD-SENT") { response.sse }
  end

  def test_request_last_event_id
    fields = Tana::Fields.new(Tana::HTTP2::HPACK::Block.new)
    fields.add("last-event-id", "evt-99")
    req = Tana::Request.new(fields, Tana::Body.new(RecordingTransport.new, 0))
    assert_equal "evt-99", req.last_event_id
  end

  def test_retry_rejects_non_integer_float
    _, response = make_response
    sse = response.sse
    assert_rule("SSE-RETRY") { sse.retry(1000.5) }
  end
end
