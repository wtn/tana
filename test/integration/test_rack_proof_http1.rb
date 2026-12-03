require "test_helper"
require "tana/http1/chunked"
require "tana/http1/request"
require "tana/http1/upgrade_request"
require "tana/http2/request_fields"
require "tana/fields"

# Tana::HTTP1::UpgradeRequest against the Lean oracle of rack-proof. The
# inputs are the authored, grammar and generated scenarios of rack-proof,
# each as written and with the fields of a WebSocket upgrade put after
# its first line. For each head that Tana accepts (UpgradeRequest.size,
# #parse and Tana::HTTP2::RequestFields.check, as Tana::Server::Upgrade
# does), the oracle has to permit acceptance, and the head length, the
# target, the Host value and the other fields have to match the oracle.
# A head that Tana refuses is not compared: Tana takes no HTTP/1.1
# request other than a WebSocket upgrade (docs/policy/http1.md). Skipped where
# RACK_PROOF is unset or the oracle of rack-proof is not built.
class TestRackProofHTTP1 < Minitest::Test
  SEED = 20_261_203
  COUNT = 10_000
  UPGRADE = "Connection: Upgrade\r\nUpgrade: websocket\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n".b
  HTTP1_STRIPPED = %w[host connection keep-alive proxy-connection transfer-encoding upgrade].freeze
  # The oracle recommends rejecting targets outside RFC 3986 (such as "{",
  # "\", or "%" without two hex digits) under HTTP-REQUEST-TARGET-INVALID,
  # while permitting raw undecoded PATH_INFO and QUERY_STRING when delivered.
  TARGET_DEVIATION = "HTTP-REQUEST-TARGET-INVALID".freeze

  def setup
    root = ENV["RACK_PROOF"]
    skip "RACK_PROOF is not set to the rack-proof directory" unless root
    skip "the rack-proof oracle is not built" unless File.executable?(File.join(root, "formal/.lake/build/bin/rackproof-oracle"))

    $LOAD_PATH.unshift(File.join(root, "lib")) unless $LOAD_PATH.include?(File.join(root, "lib"))
    require "rack_proof/oracle"
    require "rack_proof/scenario"
    require "rack_proof/grammar"
    require "rack_proof/generator"
    @root = root
  end

  def inputs
    scenarios = RackProof::Scenario.load_dir(File.join(@root, "scenarios")) + RackProof::Grammar.scenarios +
                RackProof::Generator.new(seed: SEED).take(COUNT)
    list = []
    scenarios.each do |scenario|
      input = scenario.input.to_s.b
      next if input.empty?

      list << [scenario.id, input]
      line = input.index("\n")
      list << ["#{scenario.id}+upgrade", input.byteslice(0, line + 1) + UPGRADE + input.byteslice(line + 1..)] if line
    end
    list.uniq { |_, input| input }
  end

  # [size, fields] for a head that Tana accepts, or nil.
  def tana(input)
    size = Tana::HTTP1::UpgradeRequest.size(input)
    return nil if size == 0

    parser = Tana::HTTP1::UpgradeRequest.new
    parser.parse(input, size, "http")
    fields = Tana::Fields.new(parser.block)
    Tana::HTTP2::RequestFields.check(fields)
    [size, fields]
  rescue Tana::Error
    nil
  end

  def forwarded_fields(request, upgrade)
    request.fields.filter_map do |name, value|
      key = name.downcase
      next if HTTP1_STRIPPED.include?(key) || (upgrade && key == "sec-websocket-key")
      if key == "te"
        next unless value.casecmp?("trailers")

        value = "trailers"
      end
      [key, value]
    end
  end

  def differences(verdict, leaf, size, fields)
    request = leaf.request
    host = request.fields.select { |name, _| name.casecmp?("host") }.map(&:last)
    other = forwarded_fields(request, true)
    regular = []
    fields.each { |name, value| regular << [name, value] unless name.start_with?(":") }
    found = []
    found << "head length #{leaf.consumed}, Tana #{size}" if leaf.consumed != size
    if request.target != fields[":path"] && !verdict.flatten.any? { |v| v.requirement == TARGET_DEVIATION }
      found << "target #{request.target.inspect}, Tana #{fields[":path"].inspect}"
    end
    found << "host #{host.inspect}, Tana #{fields[":authority"].inspect}" if host != [fields[":authority"]]
    found << "fields #{other.inspect}, Tana #{regular.inspect}" if other != regular
    found
  end

  def test_tana_accepts_what_the_oracle_permits_and_reads_the_same_head
    oracle = RackProof::Oracle.new
    accepted = 0
    problems = []
    inputs.each do |id, input|
      size, fields = tana(input)
      next unless size

      accepted += 1
      head = input.byteslice(0, size)
      verdict = oracle.judge(head)
      leaf = verdict.leaves.find(&:accept?)
      if leaf.nil?
        problems << "#{id}: Tana accepts and the oracle requires #{verdict.kind} (#{verdict.leaves.map(&:requirement).compact.uniq.join(", ")})\n  #{head.inspect}"
        next
      end
      found = differences(verdict, leaf, size, fields)
      problems << "#{id}: #{found.join("; ")}\n  #{head.inspect}" unless found.empty?
    end

    assert_operator accepted, :>, 1000
    assert_empty problems, "#{problems.length} disagreements with the oracle:\n#{problems.first(20).join("\n")}"
  ensure
    oracle&.close
  end

  def parse_full_http1(input)
    size = Tana::HTTP1::Request.size(input)
    return [:incomplete] if size == 0

    parser = Tana::HTTP1::Request.new
    parser.parse(input, size, "http")
    fields = Tana::Fields.new(parser.block)
    Tana::HTTP2::RequestFields.check(fields)
    return [:websocket] if parser.websocket?

    rest = input.byteslice(size, input.bytesize - size)
    if parser.chunked?
      decoder = Tana::HTTP1::Chunked.new
      consumed_body = decoder.feed(rest)
      return [:incomplete] unless decoder.done?

      [:accepted, parser, fields, decoder.take_data, size + consumed_body]
    else
      return [:incomplete] if rest.bytesize < parser.content_length

      [:accepted, parser, fields, rest.byteslice(0, parser.content_length), size + parser.content_length]
    end
  rescue Tana::Error
    [:rejected]
  end

  def test_http1_request_and_chunked_match_the_oracle
    oracle = RackProof::Oracle.new
    scenarios = RackProof::Scenario.load_dir(File.join(@root, "scenarios")) +
                RackProof::Grammar.scenarios +
                RackProof::Generator.new(seed: SEED).take(COUNT)
    accepted = 0
    problems = []

    scenarios.uniq { |s| s.input.to_s.b }.each do |scenario|
      input = scenario.input.to_s.b
      next if input.empty?

      outcome, parser, fields, body, total_consumed = parse_full_http1(input)
      next if outcome == :rejected || outcome == :websocket

      verdict = oracle.judge(input)
      if outcome == :incomplete
        if verdict.leaves.all?(&:reject?)
          problems << "#{scenario.id}: Tana treated input as incomplete, oracle requires reject (#{verdict.leaves.map(&:requirement).compact.uniq.join(", ")})\n  #{input.inspect}"
        end
        next
      end

      accepted += 1
      leaf = verdict.leaves.find(&:accept?)
      if leaf.nil?
        problems << "#{scenario.id}: Tana accepts and oracle requires #{verdict.kind} (#{verdict.leaves.map(&:requirement).compact.uniq.join(", ")})\n  #{input.inspect}"
        next
      end

      req = leaf.request
      diffs = []
      diffs << "consumed oracle=#{leaf.consumed}, tana=#{total_consumed}" if leaf.consumed != total_consumed
      diffs << "method oracle=#{req.method.inspect}, tana=#{fields[":method"].inspect}" if req.method != fields[":method"]
      if req.target != fields[":path"] && !verdict.flatten.any? { |v| v.requirement == TARGET_DEVIATION }
        diffs << "target oracle=#{req.target.inspect}, tana=#{fields[":path"].inspect}"
      end
      host = req.fields.select { |name, _| name.casecmp?("host") }.map(&:last)
      diffs << "host oracle=#{host.inspect}, tana=#{fields[":authority"].inspect}" if host != [fields[":authority"]]
      diffs << "body oracle=#{leaf.body.inspect}, tana=#{body.inspect}" if leaf.body != body
      if leaf.after && leaf.after.kind == :close && parser.keep_alive?
        diffs << "keep_alive oracle=:close (#{leaf.after.requirement}), tana=true"
      end
      oracle_fields = forwarded_fields(req, parser.websocket?)
      tana_fields = []
      fields.each { |n, v| tana_fields << [n, v] unless n.start_with?(":") }
      diffs << "fields oracle=#{oracle_fields.inspect}, tana=#{tana_fields.inspect}" if oracle_fields != tana_fields
      problems << "#{scenario.id}: #{diffs.join("; ")}\n  #{input.inspect}" unless diffs.empty?
    end

    assert_operator accepted, :>, 5000
    assert_empty problems, "#{problems.length} disagreements with the oracle:\n#{problems.first(20).join("\n")}"
  ensure
    oracle&.close
  end
end
