require "test_helper"
require "support/fuzz_targets"

begin
  require "support/llhttp_diff"
rescue LoadError
  nil
end

# One corpus through the request parser of Tana and through llhttp
# (the llhttp gem). Where both accept a request, the two agree on the
# method, the target, the fields, the body and the end of the message.
# A request that only Tana accepts has to be in LENIENT.
class TestLLHttpDifferential < Minitest::Test
  ROUNDS = 30_000

  CASES = [
    "GET / HTTP/1.1\r\nHost: a\r\n\r\n",
    "POST / HTTP/1.1\r\nHost: a\r\nContent-Length: 5\r\n\r\nhelloGET /next HTTP/1.1\r\n\r\n",
    "POST / HTTP/1.1\r\nHost: a\r\nTransfer-Encoding: chunked\r\n\r\n5\r\nhello\r\n0\r\n\r\nGET /next HTTP/1.1\r\n\r\n",
    # Content-Length against Transfer-Encoding.
    "POST / HTTP/1.1\r\nHost: a\r\nContent-Length: 5\r\nTransfer-Encoding: chunked\r\n\r\n0\r\n\r\nhello",
    "POST / HTTP/1.1\r\nHost: a\r\nTransfer-Encoding: chunked\r\nContent-Length: 5\r\n\r\n0\r\n\r\nhello",
    "POST / HTTP/1.1\r\nHost: a\r\nContent-Length: 5\r\nContent-Length: 5\r\n\r\nhello",
    "POST / HTTP/1.1\r\nHost: a\r\nContent-Length: 5\r\nContent-Length: 6\r\n\r\nhello!",
    "POST / HTTP/1.1\r\nHost: a\r\nContent-Length: 5, 5\r\n\r\nhello",
    "POST / HTTP/1.1\r\nHost: a\r\nContent-Length: +5\r\n\r\nhello",
    "POST / HTTP/1.1\r\nHost: a\r\nContent-Length: 0x5\r\n\r\nhello",
    "POST / HTTP/1.1\r\nHost: a\r\nContent-Length: 5 \r\n\r\nhello",
    "POST / HTTP/1.1\r\nHost: a\r\nContent-Length: 05\r\n\r\nhello",
    "POST / HTTP/1.1\r\nHost: a\r\nContent-Length: 1_0\r\n\r\n0123456789",
    "POST / HTTP/1.1\r\nHost: a\r\nContent-Length:\r\n\r\n",
    "POST / HTTP/1.1\r\nHost: a\r\nContent-Length: 99999999999999999999\r\n\r\n",
    "POST / HTTP/1.1\r\nHost: a\r\nTransfer-Encoding: gzip, chunked\r\n\r\n0\r\n\r\n",
    "POST / HTTP/1.1\r\nHost: a\r\nTransfer-Encoding: chunked, gzip\r\n\r\n0\r\n\r\n",
    "POST / HTTP/1.1\r\nHost: a\r\nTransfer-Encoding: chunked\r\nTransfer-Encoding: chunked\r\n\r\n0\r\n\r\n",
    "POST / HTTP/1.1\r\nHost: a\r\nTransfer-Encoding: identity\r\n\r\n",
    "POST / HTTP/1.1\r\nHost: a\r\nTransfer-Encoding: xchunked\r\n\r\n0\r\n\r\n",
    "POST / HTTP/1.1\r\nHost: a\r\nTransfer-Encoding: Chunked\r\n\r\n0\r\n\r\n",
    "POST / HTTP/1.1\r\nHost: a\r\nTransfer-Encoding:\tchunked\r\n\r\n0\r\n\r\n",
    "POST / HTTP/1.1\r\nHost: a\r\nTransfer-Encoding: \"chunked\"\r\n\r\n0\r\n\r\n",
    "POST / HTTP/1.1\r\nHost: a\r\nTransfer-Encoding: chunked;q=1\r\n\r\n0\r\n\r\n",
    "POST / HTTP/1.1\r\nHost: a\r\nTransfer_Encoding: chunked\r\n\r\n0\r\n\r\n",
    "POST / HTTP/1.0\r\nHost: a\r\nTransfer-Encoding: chunked\r\n\r\n0\r\n\r\n",
    # Whitespace around the colon, folding and bare line ends.
    "GET / HTTP/1.1\r\nHost : a\r\n\r\n",
    "GET / HTTP/1.1\r\nHost\t: a\r\n\r\n",
    "GET / HTTP/1.1\r\n Host: a\r\n\r\n",
    "GET / HTTP/1.1\r\nHost: a\r\nX-A: 1\r\n folded\r\n\r\n",
    "GET / HTTP/1.1\r\nHost: a\r\nX-A: 1\r\n\tfolded\r\n\r\n",
    "POST / HTTP/1.1\r\nHost: a\r\nContent-Length : 5\r\n\r\nhello",
    "POST / HTTP/1.1\r\nHost: a\r\nTransfer-Encoding : chunked\r\n\r\n0\r\n\r\n",
    "GET / HTTP/1.1\nHost: a\n\n",
    "GET / HTTP/1.1\r\nHost: a\n\r\n",
    "GET / HTTP/1.1\r\nHost: a\r\n\n",
    "GET / HTTP/1.1\r\nHost: a\rX: y\r\n\r\n",
    "GET / HTTP/1.1\r\nHost: a\r\nX-A: b\rc\r\n\r\n",
    "GET / HTTP/1.1\r\nHost: a\r\nX-A: b\0c\r\n\r\n",
    "GET / HTTP/1.1\r\nHost: a\r\nX-A: \x7f\r\n\r\n",
    "GET / HTTP/1.1\r\nHost: a\r\nX-A: caf\xe9\r\n\r\n",
    "GET / HTTP/1.1\r\nHost: a\r\nX-A:\r\n\r\n",
    "GET / HTTP/1.1\r\nHost: a\r\nX-A:   \r\n\r\n",
    "GET / HTTP/1.1\r\nHost: a\r\n: empty\r\n\r\n",
    "GET / HTTP/1.1\r\nHost: a\r\nX(A): 1\r\n\r\n",
    "GET / HTTP/1.1\r\nHost: a\r\nNo-Colon\r\n\r\n",
    "\r\nGET / HTTP/1.1\r\nHost: a\r\n\r\n",
    "\r\n\r\nGET / HTTP/1.1\r\nHost: a\r\n\r\n",
    # Chunk sizes, extensions and trailers.
    "POST / HTTP/1.1\r\nHost: a\r\nTransfer-Encoding: chunked\r\n\r\n5;ext=1\r\nhello\r\n0\r\n\r\n",
    "POST / HTTP/1.1\r\nHost: a\r\nTransfer-Encoding: chunked\r\n\r\n5;ext=\"a\\\"b\"\r\nhello\r\n0\r\n\r\n",
    "POST / HTTP/1.1\r\nHost: a\r\nTransfer-Encoding: chunked\r\n\r\n5 \r\nhello\r\n0\r\n\r\n",
    "POST / HTTP/1.1\r\nHost: a\r\nTransfer-Encoding: chunked\r\n\r\n 5\r\nhello\r\n0\r\n\r\n",
    "POST / HTTP/1.1\r\nHost: a\r\nTransfer-Encoding: chunked\r\n\r\n0x5\r\nhello\r\n0\r\n\r\n",
    "POST / HTTP/1.1\r\nHost: a\r\nTransfer-Encoding: chunked\r\n\r\n+5\r\nhello\r\n0\r\n\r\n",
    "POST / HTTP/1.1\r\nHost: a\r\nTransfer-Encoding: chunked\r\n\r\n5\nhello\n0\n\n",
    "POST / HTTP/1.1\r\nHost: a\r\nTransfer-Encoding: chunked\r\n\r\n5\r\nhello\n0\r\n\r\n",
    "POST / HTTP/1.1\r\nHost: a\r\nTransfer-Encoding: chunked\r\n\r\n5\r\nhelloXX0\r\n\r\n",
    "POST / HTTP/1.1\r\nHost: a\r\nTransfer-Encoding: chunked\r\n\r\n5\r\nhello\r\n00000\r\n\r\n",
    "POST / HTTP/1.1\r\nHost: a\r\nTransfer-Encoding: chunked\r\n\r\nfffffffffffffffff\r\n",
    "POST / HTTP/1.1\r\nHost: a\r\nTransfer-Encoding: chunked\r\n\r\n5\r\nhello\r\n0\r\nX-T: 1\r\n\r\n",
    "POST / HTTP/1.1\r\nHost: a\r\nTransfer-Encoding: chunked\r\n\r\n5\r\nhello\r\n0\r\nX-T : 1\r\n\r\n",
    "POST / HTTP/1.1\r\nHost: a\r\nTransfer-Encoding: chunked\r\n\r\n5\r\nhello\r\n0\r\nContent-Length: 3\r\n\r\n",
    # The request line.
    "GET  / HTTP/1.1\r\nHost: a\r\n\r\n",
    "GET /\tx HTTP/1.1\r\nHost: a\r\n\r\n",
    "GET / HTTP/1.1 \r\nHost: a\r\n\r\n",
    "GET /a b HTTP/1.1\r\nHost: a\r\n\r\n",
    "GET / HTTP/1.2\r\nHost: a\r\n\r\n",
    "GET / HTTP/2.0\r\nHost: a\r\n\r\n",
    "GET / http/1.1\r\nHost: a\r\n\r\n",
    "GET / HTTP/1.10\r\nHost: a\r\n\r\n",
    "GET /\r\nHost: a\r\n\r\n",
    "get / HTTP/1.1\r\nHost: a\r\n\r\n",
    "G\0T / HTTP/1.1\r\nHost: a\r\n\r\n",
    "GET /caf\xc3\xa9 HTTP/1.1\r\nHost: a\r\n\r\n",
    "GET /a#frag HTTP/1.1\r\nHost: a\r\n\r\n",
    "GET http://a/x HTTP/1.1\r\nHost: a\r\n\r\n",
    "OPTIONS * HTTP/1.1\r\nHost: a\r\n\r\n",
    "CONNECT a:443 HTTP/1.1\r\nHost: a:443\r\n\r\n",
    "GET / HTTP/1.1\r\n\r\n",
    "GET / HTTP/1.1\r\nHost: a\r\nHost: b\r\n\r\n",
    "GET / HTTP/1.1\r\nHost: a, b\r\n\r\n",
    "GET / HTTP/1.0\r\n\r\n",
    "GET / HTTP/1.1\r\nHost: a\r\nConnection: close\r\nUpgrade: h2c\r\n\r\n",
  ].map(&:b).freeze

  # [llhttp reason, why Tana takes the request]. Tana accepts these
  # where llhttp 8.1.0 refuses.
  LENIENT = [
    ["HPE_INVALID_METHOD", "llhttp knows a fixed list of methods; Tana takes a token (RFC 9110 9.1)"],
  ].freeze

  def setup
    skip "the llhttp gem is not installed" unless defined?(LLHttpDiff)
  end

  # The fields that the parser of Tana keeps out of the request.
  DROPPED = %w[connection keep-alive proxy-connection transfer-encoding upgrade te].freeze
  NEXT = "GET /next HTTP/1.1\r\nHost: b\r\n\r\n".b.freeze

  # The fields of llhttp before the body, as Tana reports them: no
  # trailing whitespace, and no connection fields.
  def head_fields(wire, fields, websocket)
    count = Tana::HTTP1::Request.size(wire, 8192)
    head = wire.byteslice(0, count)
    fields = fields.first(head.scan(/\r\n(?=[^\r\n])/).length)
    fields = fields.reject { |name, _| DROPPED.include?(name) || websocket && name == "sec-websocket-key" }
    fields.map { |name, value| [name, value.sub(/[ \t]+\z/, "")] }
  end

  # nil when the two agree, or a line for the report.
  def compare(wire)
    tana = LLHttpDiff.tana(wire)
    reference = LLHttpDiff.llhttp(wire)
    return nil if tana[0] == :reject || tana[0] == reference[0] && tana[0] == :incomplete
    if reference[0] == :reject
      return nil if tana[0] == :incomplete
      return nil if LENIENT.any? { |reason, _| reference[1].include?(reason) }

      return "Tana accepts, llhttp refuses (#{reference[1]}): #{wire.inspect}"
    end
    # Tana waits for more of a head that llhttp takes as complete. With
    # the next request of the connection behind it, Tana has to refuse.
    return nil if tana[0] == :incomplete && LLHttpDiff.tana(wire.byteslice(0, reference[6]) + NEXT)[0] == :reject
    return "Tana #{tana[0]}, llhttp #{reference[0]}: #{wire.inspect}" unless tana[0] == reference[0]

    fields = head_fields(wire, reference[4], tana[8])
    host = fields.find { |name, _| name == "host" }
    fields = fields.reject { |name, _| name == "host" }
    mine = [tana[1], tana[2], tana[3], tana[4], tana[5], tana[6], tana[7]]
    theirs = [reference[1], reference[2], reference[3], fields, reference[5], reference[6], host && host[1]]
    return nil if mine == theirs

    "Tana #{mine.inspect}, llhttp #{theirs.inspect}: #{wire.inspect}"
  end

  def test_cases
    report = CASES.filter_map { |wire| compare(wire) }

    assert_empty report, report.join("\n")
  end

  def test_both_accept_the_plain_requests
    CASES.first(3).each do |wire|
      assert_equal :ok, LLHttpDiff.tana(wire)[0]
      assert_equal :ok, LLHttpDiff.llhttp(wire)[0]
    end
  end

  def test_mutations
    random = Random.new(20_261_220)
    tokens = Fuzz::Targets::HTTP1_TOKENS + Fuzz::Targets::CHUNKED_TOKENS
    report = []
    accepted = 0
    ROUNDS.times do
      wire = Fuzz.mutate(random, CASES[random.rand(CASES.length)], CASES, tokens)
      accepted += 1 if LLHttpDiff.tana(wire)[0] == :ok
      line = compare(wire)
      report << line if line
    end

    assert_operator accepted, :>, ROUNDS / 50
    assert_empty report, "#{report.length} differences\n#{report.first(20).join("\n")}"
  end
end
