require "test_helper"
require "json"
require "rbconfig"

# rack-proof against Tana behind HAProxy and behind nginx, with the
# baselines of test/integration/rack_proof. A failure
# outside the baseline fails the test. Skipped where RACK_PROOF is unset,
# the oracle of rack-proof is not built, or the proxy is not installed.
class TestRackProof < Minitest::Test
  ROOT = File.expand_path("../..", __dir__)

  def run_rack_proof(proxy, command)
    rack_proof = ENV["RACK_PROOF"]
    skip "RACK_PROOF is not set to the rack-proof directory" unless rack_proof
    skip "the rack-proof oracle is not built" unless File.executable?(File.join(rack_proof, "formal/.lake/build/bin/rackproof-oracle"))
    skip "#{proxy} is not installed" unless system(*command, out: File::NULL, err: File::NULL)

    output = IO.popen([RbConfig.ruby, File.join(ROOT, "test/integration/rack_proof/run.rb"), proxy, "--format", "json"], err: File::NULL, &:read)
    report = JSON.parse(output)
    new_failures = report["failures"].reject { |failure| failure["known"] }.flat_map do |failure|
      failure["findings"].map { |finding| "#{failure["scenario"]} #{finding["requirement"]}: #{finding["message"]}\n  #{failure["reproduce"]}" }
    end

    assert_empty new_failures, "#{new_failures.length} failures outside the baseline:\n#{new_failures.first(20).join("\n")}"
    assert report["pass"], report["summary"].to_s
  end

  def test_behind_haproxy
    run_rack_proof("haproxy", [ENV.fetch("HAPROXY", "haproxy"), "-v"])
  end

  def test_behind_nginx
    run_rack_proof("nginx", [ENV.fetch("NGINX", "nginx"), "-v"])
  end
end
