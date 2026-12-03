require "test_helper"
require "support/fuzz_targets"

# A short seeded mutation run of each parser target, and a replay of the
# inputs that bench/fuzz.rb saved in test/fuzz.
class TestFuzz < Minitest::Test
  ROUNDS = defined?(TANA_FUZZ_ROUNDS) ? TANA_FUZZ_ROUNDS : 10_000
  SAVED = File.expand_path("fuzz", __dir__)

  def describe(findings)
    findings.map { |input, error| "#{error.class}: #{error.message[0, 200]} for #{input.inspect[0, 200]}" }.join("\n")
  end

  Fuzz::Targets::ALL.each do |name, (seeds, tokens, target)|
    define_method("test_#{name}_mutations") do
      findings, _corpus, runs = Fuzz.loop(target, seeds, tokens, seed: 20_261_220, rounds: ROUNDS)

      assert_equal ROUNDS, runs
      assert_empty findings, describe(findings)
    end

    define_method("test_#{name}_seeds_and_saved_inputs") do
      inputs = seeds.map(&:b) + Dir[File.join(SAVED, "#{name}-*.bin")].sort.map { |path| File.binread(path) }
      findings = inputs.filter_map { |input| (error = Fuzz.run(target, input)) && [input, error] }

      assert_empty findings, describe(findings)
    end
  end

  # The harness reports an exception other than Tana::Error, and a run
  # above the time limit.
  def test_findings_are_reported
    crash = ->(input) { raise ArgumentError, "boom" if input.include?("\0") }
    findings, = Fuzz.loop(crash, ["abc"], ["\0".b], seed: 1, rounds: 200)

    assert_equal 1, findings.length
    assert_instance_of ArgumentError, findings[0][1]
    assert_nil Fuzz.run(->(_input) { raise Tana::Error.new("RULE", "refused") }, "x")
    assert_instance_of Fuzz::Hang, Fuzz.run(->(_input) { sleep }, "x", 0.05)
    assert_instance_of Fuzz::Violation, Fuzz.run(->(_input) { Fuzz.check(false, "broken") }, "x")
  end
end
