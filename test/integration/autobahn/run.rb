# Runs the Autobahn Testsuite (crossbario/autobahn-testsuite) against Tana's
# threaded and reactor WebSocket servers over HTTP/1.1.
#
#   ruby -Ilib test/integration/autobahn/run.rb [cases...]
#
# Note: sections 12.* and 13.* (permessage-deflate stress tests) need ~6 GB of
# VM memory under macOS Podman (`podman machine set --memory 6144`).
#
# Environment variables:
#   TANA_AUTOBAHN_RUNTIME  docker or podman (auto-detected by default)
#   TANA_AUTOBAHN_MODES    comma-separated: threaded,reactor (default: threaded,reactor)
#   TANA_AUTOBAHN_REPORT   directory to keep the HTML/JSON report (default: temp dir)

require "fileutils"
require "json"
require "rbconfig"
require "tmpdir"

ROOT = File.expand_path("../../..", __dir__)
IMAGE = ENV.fetch("TANA_AUTOBAHN_IMAGE", "docker.io/crossbario/autobahn-testsuite")
MODES = ENV.fetch("TANA_AUTOBAHN_MODES", "threaded,reactor").split(",").map(&:strip).reject(&:empty?)
CASES = ARGV.empty? ? ["*"] : ARGV

def detect_runtime
  if ENV["TANA_AUTOBAHN_RUNTIME"] && !ENV["TANA_AUTOBAHN_RUNTIME"].empty?
    return ENV["TANA_AUTOBAHN_RUNTIME"]
  end

  %w[podman docker].find { |cmd| system(cmd, "--version", out: File::NULL, err: File::NULL) }
end

def container_host(runtime)
  if RUBY_PLATFORM.include?("linux")
    "127.0.0.1"
  elsif runtime == "podman"
    "host.containers.internal"
  else
    "host.docker.internal"
  end
end

def wait_for_port(ready_file, pid, timeout = 15.0)
  deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + timeout
  while Process.clock_gettime(Process::CLOCK_MONOTONIC) < deadline
    if File.exist?(ready_file)
      text = File.read(ready_file).strip
      return text.to_i unless text.empty?
    end
    raise "echo server exited early" if Process.waitpid(pid, Process::WNOHANG)

    sleep(0.05)
  end
  raise "timed out waiting for echo server"
end

def stop_pid(pid)
  Process.kill("TERM", pid)
  deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 2.0
  while Process.clock_gettime(Process::CLOCK_MONOTONIC) < deadline
    return if Process.waitpid(pid, Process::WNOHANG)

    sleep(0.05)
  end
  Process.kill("KILL", pid)
  Process.waitpid(pid)
rescue Errno::ESRCH, Errno::ECHILD
  nil
end

runtime = detect_runtime || abort("neither podman nor docker is installed")
bind_host = RUBY_PLATFORM.include?("linux") ? "127.0.0.1" : "0.0.0.0"
target_host = container_host(runtime)

tmp_root = File.join(ROOT, "tmp")
FileUtils.mkdir_p(tmp_root)
work_dir = Dir.mktmpdir("autobahn-", tmp_root)
config_dir = File.join(work_dir, "config")
report_dir = ENV["TANA_AUTOBAHN_REPORT"] ? File.expand_path(ENV["TANA_AUTOBAHN_REPORT"]) : File.join(work_dir, "reports")
FileUtils.mkdir_p(config_dir)
FileUtils.mkdir_p(report_dir)

pids = []
begin
  servers = MODES.map do |mode|
    ready_file = File.join(work_dir, "ready-#{mode}")
    pid = Process.spawn(
      RbConfig.ruby, "-I", File.join(ROOT, "lib"),
      File.join(__dir__, "server.rb"), mode, bind_host, "0", ready_file,
    )
    pids << pid
    port = wait_for_port(ready_file, pid)
    { "agent" => "tana-#{mode}", "url" => "ws://#{target_host}:#{port}" }
  end

  config = {
    "outdir" => "/reports",
    "servers" => servers,
    "cases" => CASES,
    "exclude-cases" => [],
    "exclude-agent-cases" => {},
  }
  File.write(File.join(config_dir, "fuzzingclient.json"), JSON.pretty_generate(config))

  cmd = [runtime, "run", "--rm", "-e", "PYTHONUNBUFFERED=1"]
  cmd << "--net=host" if RUBY_PLATFORM.include?("linux")
  cmd += [
    "-v", "#{config_dir}:/config:ro",
    "-v", "#{report_dir}:/reports",
    IMAGE,
    "wstest", "-m", "fuzzingclient", "-s", "/config/fuzzingclient.json",
  ]
  ok = system(*cmd)
  abort("autobahn container failed (#{$?.inspect})") unless ok

  index_path = File.join(report_dir, "index.json")
  abort("missing report #{index_path}") unless File.exist?(index_path)

  report = JSON.parse(File.read(index_path))
  expected_agents = MODES.map { |mode| "tana-#{mode}" }
  missing_agents = expected_agents - report.keys
  abort("missing agents in report: #{missing_agents.join(", ")}") unless missing_agents.empty?

  any_failed = false
  report.each do |agent, cases|
    if CASES == ["*"] && cases.size < 517
      puts "#{agent}: incomplete run (#{cases.size} cases, expected at least 517)"
      any_failed = true
    end
    counts = Hash.new(0)
    failures = []
    non_strict = []
    cases.each do |case_id, outcome|
      behavior = outcome["behavior"]
      close_behavior = outcome["behaviorClose"]
      counts[behavior] += 1
      if %w[6.4.1 6.4.2 6.4.3 6.4.4].include?(case_id)
        code = outcome["remoteCloseCode"]
        unless behavior == "OK" && close_behavior == "OK" && code == 1007
          failures << "#{case_id} (behavior=#{behavior}, close=#{close_behavior}, code=#{code})"
        end
      elsif !%w[OK INFORMATIONAL NON-STRICT].include?(behavior) ||
            !%w[OK INFORMATIONAL NON-STRICT].include?(close_behavior)
        failures << "#{case_id} (behavior=#{behavior}, close=#{close_behavior})"
      elsif behavior == "NON-STRICT" || close_behavior == "NON-STRICT"
        non_strict << "#{case_id} (behavior=#{behavior}, close=#{close_behavior})"
      end
    end
    puts "#{agent}: #{cases.size} cases (OK=#{counts["OK"]}, NON-STRICT=#{counts["NON-STRICT"]}, INFORMATIONAL=#{counts["INFORMATIONAL"]}, FAILED=#{counts["FAILED"]}, UNIMPLEMENTED=#{counts["UNIMPLEMENTED"]})"
    non_strict.sort.each { |item| puts "  NON-STRICT #{item}" }
    failures.sort.each { |item| puts "  FAILED #{item}" }
    any_failed = true unless failures.empty?
  end
  exit(any_failed ? 1 : 0)
ensure
  pids.each { |pid| stop_pid(pid) }
  FileUtils.remove_entry(work_dir) if ENV["TANA_AUTOBAHN_REPORT"].nil? && Dir.exist?(work_dir)
end
