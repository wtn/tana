require "tempfile"

module ExpectedStderr
  # Forked workers inherit the file. A StringIO would lose their output.
  def run
    return super if ENV["TANA_TEST_VERBOSE"]

    Tempfile.create("tana-stderr") do |log|
      log.sync = true
      original = $stderr
      begin
        $stderr = log
        result = super
      ensure
        $stderr = original
        log.rewind
        log.each_line do |line|
          original.write(line) unless result&.passed? && expected_stderr?(line)
        end
      end
      result
    end
  end
end

module WorkerDiagnostics
  include ExpectedStderr

  def expected_stderr?(line)
    case name
    when "test_cluster_replaces_worker_after_reactor_thread_exits"
      line.match?(/\Atana: worker \d+ (?:failed: RuntimeError: reactor thread exited|\(pid \d+\) exited, respawning)$/)
    when "test_repeated_crashes_back_off", "test_cluster_reactor_respawns_crashed_worker"
      line.match?(/\Atana: worker \d+ \(pid \d+\) exited, respawning$/)
    when "test_reaper_leaves_unrelated_child_to_its_owner"
      line.match?(/\Atana: worker \d+ \(pid \d+\) recycled, respawning$/)
    else
      line.match?(/\Atana: worker \d+ \(pid \d+\) (?:reached .+, recycling|replaced by pid \d+)$/)
    end
  end
end
