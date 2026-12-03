# Runs rack-proof against Tana behind a proxy, with the baseline of the
# proxy in this directory:
#
#   RACK_PROOF=/path/to/rack-proof ruby test/integration/rack_proof/run.rb haproxy|nginx [rack-proof run arguments]
#
# The seed is fixed, so the generated scenarios match the baseline. Pass
# --update-baseline to write the failures of the run to the baseline.
# rack-proof runs from its own directory without bundler, and its oracle
# has to be built (`cd formal && lake build`). Exits with the status of
# rack-proof: 0 with no failure outside the baseline, 1 with one, 2 on a
# setup error.

require "rbconfig"

SEED = 20_261_203

proxy = ARGV.shift
abort "usage: run.rb haproxy|nginx [rack-proof run arguments]" unless %w[haproxy nginx].include?(proxy)
root = ENV.fetch("RACK_PROOF") { abort "run.rb: set RACK_PROOF to the rack-proof directory" }
here = __dir__
command = [
  RbConfig.ruby, "-I", File.join(root, "lib"), "-r", File.join(here, "adapter.rb"), File.join(root, "exe/rack-proof"), "run",
  "--server", "tana-#{proxy}", "--seed", SEED.to_s, "--baseline", File.join(here, "baseline-#{proxy}.json"), *ARGV,
]
exit(system(*command, chdir: root) ? 0 : $?.exitstatus || 2)
