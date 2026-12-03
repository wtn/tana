# Coverage-guided mutation fuzzing of the parsers.
#
#   ruby bench/fuzz.rb [target ...] [--seconds S] [--seed N] [--save DIR]
#
# The targets are in test/support/fuzz_targets.rb. A finding is written
# to DIR (test/fuzz by default) as <target>-<crc>.bin, and
# test/test_fuzz.rb replays the files there.
require "coverage"
Coverage.setup(branches: true)
Coverage.resume

$LOAD_PATH.unshift File.expand_path("../lib", __dir__), File.expand_path("../test", __dir__)
require "optparse"
require "support/fuzz_targets"

seconds = 30.0
seed = Random.new_seed & 0xffffffff
save = File.expand_path("../test/fuzz", __dir__)
OptionParser.new do |options|
  options.on("--seconds S", Float) { |value| seconds = value }
  options.on("--seed N", Integer) { |value| seed = value }
  options.on("--save DIR") { |value| save = value }
end.parse!

names = ARGV.empty? ? Fuzz::Targets::ALL.keys : ARGV
failed = false
names.each do |name|
  seeds, tokens, target = Fuzz::Targets::ALL.fetch(name)
  findings, corpus, runs = Fuzz.loop(target, seeds, tokens, seed: seed, seconds: seconds, coverage: true)
  puts format("%-10s seed %d: %d runs, %.0f runs/s, corpus %d, %d findings", name, seed, runs, runs / seconds, corpus.length, findings.length)
  findings.each do |input, error|
    failed = true
    path = File.join(save, format("%s-%08x.bin", name, Zlib.crc32(input)))
    Dir.mkdir(save) unless Dir.exist?(save)
    File.binwrite(path, input)
    puts "  #{error.class}: #{error.message[0, 300]}"
    puts "    #{error.backtrace.reject { |line| line.include?("/timeout") }.first(3).join("\n    ")}" if error.backtrace
    puts "    saved #{path}"
  end
end
exit 1 if failed
