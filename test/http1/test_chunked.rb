require "test_helper"
require "tana/http1/chunked"

class TestHTTP1Chunked < Minitest::Test
  include TanaTest

  def test_decodes_single_and_multiple_chunks
    decoder = Tana::HTTP1::Chunked.new(1024)
    wire = "5\r\nhello\r\n6\r\n world\r\n0\r\n\r\n"
    consumed = decoder.feed(wire)

    assert_equal wire.bytesize, consumed
    assert_predicate decoder, :done?
    assert_equal "hello world", decoder.take_data
    assert_equal 11, decoder.total_bytes
    assert_nil decoder.trailers
  end

  def test_byte_by_byte_streaming_and_leftover_bytes
    decoder = Tana::HTTP1::Chunked.new(1024)
    wire = "4\r\nWiki\r\n5\r\npedia\r\nE\r\n in\r\n\r\nchunks.\r\n0\r\n\r\nGET /next HTTP/1.1\r\n"
    out = String.new(encoding: Encoding::BINARY)
    pos = 0
    while pos < wire.bytesize && !decoder.done?
      n = decoder.feed(wire.byteslice(pos, 1))
      pos += n
      chunk = decoder.take_data
      out.append_as_bytes(chunk) unless chunk.empty?
    end

    assert_predicate decoder, :done?
    assert_equal "Wikipedia in\r\n\r\nchunks.", out
    assert_equal "GET /next HTTP/1.1\r\n", wire.byteslice(pos, wire.bytesize - pos)
  end

  def test_decodes_trailers
    decoder = Tana::HTTP1::Chunked.new(1024)
    wire = "3\r\nabc\r\n0\r\nX-Checksum: deadbeef\r\nX-Note: ok\r\n\r\nNEXT"
    consumed = decoder.feed(wire)

    assert_predicate decoder, :done?
    assert_equal wire.bytesize - 4, consumed
    assert_equal "abc", decoder.take_data
    refute_nil decoder.trailers
    assert_equal "deadbeef", decoder.trailers["x-checksum"]
    assert_equal "ok", decoder.trailers["x-note"]
  end

  def test_empty_chunked_body
    decoder = Tana::HTTP1::Chunked.new(1024)
    consumed = decoder.feed("0\r\n\r\n")

    assert_equal 5, consumed
    assert_predicate decoder, :done?
    assert_equal "", decoder.take_data
    assert_equal 0, decoder.total_bytes
  end

  def test_enforces_max_body_size
    decoder = Tana::HTTP1::Chunked.new(10)
    assert_rule("LIMIT-BODY") { decoder.feed("b\r\n0123456789a\r\n0\r\n\r\n") }

    decoder2 = Tana::HTTP1::Chunked.new(10)
    decoder2.feed("6\r\n123456\r\n")
    assert_rule("LIMIT-BODY") { decoder2.feed("5\r\n78901\r\n0\r\n\r\n") }
  end

  def test_rejects_malformed_chunks_and_smuggling
    cases = {
      # Bare LF in chunk size
      "5\nhello\r\n0\r\n\r\n" => "HTTP1-CHUNK-SIZE",
      # Leading space or sign in chunk size
      " 5\r\nhello\r\n0\r\n\r\n" => "HTTP1-CHUNK-SIZE",
      "+5\r\nhello\r\n0\r\n\r\n" => "HTTP1-CHUNK-SIZE",
      "-5\r\nhello\r\n0\r\n\r\n" => "HTTP1-CHUNK-SIZE",
      # Chunk extension rejected
      "5;ext=1\r\nhello\r\n0\r\n\r\n" => "HTTP1-CHUNK-SIZE",
      # Non-hex digit
      "5g\r\nhello\r\n0\r\n\r\n" => "HTTP1-CHUNK-SIZE",
      # Too many hex digits
      "12345678901234567\r\n" => "HTTP1-CHUNK-SIZE",
      # Bad CRLF after chunk data
      "5\r\nhello\n\n0\r\n\r\n" => "HTTP1-CHUNK-CRLF",
      "5\r\nhelloXX0\r\n\r\n" => "HTTP1-CHUNK-CRLF",
      # Malformed trailer
      "0\r\nBad Trailer: 1\r\n\r\n" => "HTTP1-FIELD-NAME",
      "0\r\nX-A: 1\n\r\n" => "HTTP1-LINE-END",
      "0\r\n:status: 200\r\n\r\n" => "HTTP1-FIELD-NAME",
      "0\r\nX_Bad: 1\r\n\r\n" => "REQUEST-FIELD-UNDERSCORE",
    }

    cases.each do |wire, rule|
      decoder = Tana::HTTP1::Chunked.new(1024)
      assert_rule(rule) { decoder.feed(wire) }
    end
  end

  def test_hex_case_leading_zeros_and_offset_feeding
    decoder = Tana::HTTP1::Chunked.new(1024)
    wire = "PREFIX000a\r\n0123456789\r\n000A\r\nabcdefghij\r\n0000\r\n\r\nTAIL"
    consumed = decoder.feed(wire, 6)

    assert_predicate decoder, :done?
    assert_equal wire.bytesize - 6 - 4, consumed
    assert_equal "0123456789abcdefghij", decoder.take_data
    assert_equal 20, decoder.total_bytes
  end

  def test_trailer_limits_and_forbidden_trailer_fields
    # Exact MAX_TRAILER_FIELDS (32) accepted; 33 rejected.
    t32 = "0\r\n" + Array.new(32) { |i| "X-T#{i}: v\r\n" }.join + "\r\n"
    dec32 = Tana::HTTP1::Chunked.new(1024)
    dec32.feed(t32)
    assert_predicate dec32, :done?
    assert_equal "v", dec32.trailers["x-t31"]

    t33 = "0\r\n" + Array.new(33) { |i| "X-T#{i}: v\r\n" }.join + "\r\n"
    assert_rule("HTTP1-TRAILER-FIELDS") { Tana::HTTP1::Chunked.new(1024).feed(t33) }

    # Trailer byte limit enforced.
    huge_trailer = "0\r\nX-Big: " + ("a" * Tana::HTTP1::Chunked::MAX_TRAILER_BYTES) + "\r\n\r\n"
    assert_rule("HTTP1-TRAILER-LENGTH") { Tana::HTTP1::Chunked.new(1024).feed(huge_trailer) }

    # Empty trailer value and HTAB inside trailer value accepted.
    dec_ws = Tana::HTTP1::Chunked.new(1024)
    dec_ws.feed("0\r\nX-Empty:\r\nX-Tab: \t a\tb \t\r\n\r\n")
    assert_equal "", dec_ws.trailers["x-empty"]
    assert_equal "a\tb", dec_ws.trailers["x-tab"]

    # Forbidden connection-specific headers, control chars, folded lines, bare CR in trailers.
    bad = {
      "0\r\nConnection: close\r\n\r\n" => "REQUEST-CONNECTION-FIELD",
      "0\r\nTransfer-Encoding: chunked\r\n\r\n" => "REQUEST-CONNECTION-FIELD",
      "0\r\nKeep-Alive: timeout=5\r\n\r\n" => "REQUEST-CONNECTION-FIELD",
      "0\r\nX-Ctrl: a\x00b\r\n\r\n" => "HTTP1-FIELD-VALUE",
      "0\r\nX-A: 1\r\n 2\r\n\r\n" => "HTTP1-FIELD-NAME",
      "0\r\nX-A: 1\rX-B: 2\r\n\r\n" => "HTTP1-LINE-END",
      "0\r\nNoColon\r\n\r\n" => "HTTP1-FIELD-NAME",
      "5\rX\r\nhello\r\n0\r\n\r\n" => "HTTP1-CHUNK-SIZE",
    }
    bad.each do |wire, rule|
      assert_rule(rule) { Tana::HTTP1::Chunked.new(1024).feed(wire) }
    end
  end

  def test_byte_by_byte_trailers_and_max_hex_digits
    wire = "1\r\na\r\n0\r\nX-One: 1\r\nX-Two: 2\r\n\r\n"
    dec = Tana::HTTP1::Chunked.new(1024)
    pos = 0
    while pos < wire.bytesize && !dec.done?
      pos += dec.feed(wire.byteslice(pos, 1))
    end
    assert_predicate dec, :done?
    assert_equal wire.bytesize, pos
    assert_equal "a", dec.take_data
    assert_equal ["1", "2"], [dec.trailers["x-one"], dec.trailers["x-two"]]

    # 15 hex digits accepted for 0; 16 hex digits rejected.
    dec15 = Tana::HTTP1::Chunked.new(1024)
    dec15.feed("#{"0" * 15}\r\n\r\n")
    assert_predicate dec15, :done?
    assert_rule("HTTP1-CHUNK-SIZE") { Tana::HTTP1::Chunked.new(1024).feed("#{"0" * 16}\r\n\r\n") }
  end

  def test_split_input_matches_whole_input
    random = Random.new(7)
    sizes = ["1", "0a", "1F", "00000000000003", "000000000000010", "0000000000000010", "g", "1;x", "", "-1"]
    300.times do
      wire = +""
      random.rand(1..4).times do
        size = sizes.sample(random: random)
        wire << size << (random.rand(12) == 0 ? "\n" : "\r\n") << ("x" * size.to_i(16).abs) << (random.rand(12) == 0 ? "\rx" : "\r\n")
      end
      wire << "0\r\n\r\n"
      results = [wire.bytesize, 1, 3].map do |step|
        decoder = Tana::HTTP1::Chunked.new
        data = +""
        begin
          wire.scan(/.{1,#{step}}/m) { |piece| decoder.feed(piece) unless decoder.done?; data << decoder.take_data }
          [data, decoder.done?]
        rescue Tana::Error => e
          e.rule
        end
      end
      assert_equal 1, results.uniq.length, wire.inspect
    end
  end
end
