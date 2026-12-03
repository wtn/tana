require "coverage"
require "timeout"
require "zlib"

# Mutation fuzzing of the parsers. A target takes one input and raises
# Fuzz::Violation when an invariant fails. Tana::Error is the expected
# refusal. Another exception, or a run above the time limit, is a finding.
module Fuzz
  class Violation < StandardError; end
  class Hang < StandardError; end

  LIB = File.expand_path("../../lib", __dir__)
  MAX_INPUT = 4096
  TIME_LIMIT = 2.0

  def self.check(condition, message)
    raise Violation, message unless condition
  end

  # A generator seeded by the input, for splits that replay.
  def self.random_for(input)
    Random.new(Zlib.crc32(input))
  end

  # The input in pieces of 1 to 9 bytes.
  def self.pieces(input)
    random = random_for(input)
    out = []
    position = 0
    while position < input.bytesize
      size = 1 + random.rand(9)
      out << input.byteslice(position, size)
      position += size
    end
    out
  end

  # Runs the target. Returns nil, or the exception of a finding.
  def self.run(target, input, limit = TIME_LIMIT)
    Timeout.timeout(limit, Hang) { target.call(input) }
    nil
  rescue Tana::Error
    nil
  rescue StandardError, SystemStackError, NoMemoryError => e
    e
  end

  INTERESTING = [0, 1, 0x0a, 0x0d, 0x20, 0x7f, 0x80, 0xff].freeze

  def self.mutate(random, input, corpus, tokens)
    out = input.dup
    (1 + random.rand(4)).times do
      position = random.rand(out.bytesize + 1)
      case random.rand(9)
      when 0 then out.setbyte(position, random.rand(256)) if position < out.bytesize
      when 1 then out.setbyte(position, INTERESTING[random.rand(INTERESTING.length)]) if position < out.bytesize
      when 2 then out.setbyte(position, out.getbyte(position) ^ (1 << random.rand(8))) if position < out.bytesize
      when 3 then out.bytesplice(position, random.rand(8), "")
      when 4 then out.bytesplice(position, 0, random.bytes(1 + random.rand(4)))
      when 5 then out.bytesplice(position, 0, tokens[random.rand(tokens.length)]) unless tokens.empty?
      when 6
        other = corpus[random.rand(corpus.length)]
        start = random.rand(other.bytesize + 1)
        out.bytesplice(position, 0, other.byteslice(start, random.rand(64)))
      when 7
        length = random.rand(32)
        out.bytesplice(position, 0, out.byteslice(random.rand(out.bytesize + 1), length).to_s * (1 + random.rand(3)))
      else out.bytesplice(position, out.bytesize - position, "") if random.rand(4) == 0
      end
    end
    out.bytesplice(MAX_INPUT, out.bytesize - MAX_INPUT, "") if out.bytesize > MAX_INPUT
    out
  end

  # The branches of lib/ taken so far, as a flat list of counts.
  def self.branches
    out = []
    Coverage.peek_result.each do |path, data|
      next unless path.start_with?(LIB)

      data[:branches].each_value { |targets| targets.each_value { |count| out << (count > 0) } }
    end
    out
  end

  # Runs mutations of the corpus for rounds inputs or until the deadline.
  # With coverage, an input that takes a new branch joins the corpus.
  # Returns [findings, corpus, runs], findings as [input, exception].
  def self.loop(target, seeds, tokens, seed:, rounds: nil, seconds: nil, coverage: false)
    random = Random.new(seed)
    corpus = seeds.map(&:b)
    findings = []
    seen = {}
    known = coverage ? branches : nil
    runs = 0
    deadline = seconds && Process.clock_gettime(Process::CLOCK_MONOTONIC) + seconds
    corpus.each do |input|
      error = run(target, input)
      findings << [input, error] if error
    end
    while (rounds.nil? || runs < rounds) && (deadline.nil? || Process.clock_gettime(Process::CLOCK_MONOTONIC) < deadline)
      input = mutate(random, corpus[random.rand(corpus.length)], corpus, tokens)
      runs += 1
      error = run(target, input)
      if error
        key = "#{error.class}:#{error.backtrace&.find { |line| !line.include?("support/fuzz.rb") }}"
        findings << [input, error] unless seen[key]
        seen[key] = true
        next
      end
      next unless coverage

      now = branches
      next if now == known

      known = now
      corpus << input
    end
    [findings, corpus, runs]
  end
end
