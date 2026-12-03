require "bundler/gem_tasks"
require "minitest/test_task"

UNIT = ["test/test_*.rb", "test/{field_value,http1,http2,websocket,server}/**/test_*.rb"].freeze
INTEGRATION = {
  proxies: %w[test/integration/test_server_proxies.rb test/integration/test_client_nginx.rb test/integration/test_tls.rb],
  rails: %w[test/integration/test_rails.rb test/integration/test_rails_active_record.rb test/integration/test_action_cable.rb],
  h2spec: %w[test/integration/test_h2spec.rb],
  rack_proof: %w[test/integration/test_rack_proof.rb test/integration/test_rack_proof_http1.rb],
}.freeze

# The tests that need no external program.
Minitest::TestTask.create(:test) do |task|
  task.test_globs = UNIT
end

namespace :test do
  # Skipped where the program of a test is not installed.
  INTEGRATION.each do |name, files|
    Minitest::TestTask.create(name) do |task|
      task.test_globs = files
    end
  end

  Minitest::TestTask.create(:integration) do |task|
    task.test_globs = ["test/integration/test_*.rb"]
  end

  Minitest::TestTask.create(:all) do |task|
    task.test_globs = [*UNIT, "test/integration/test_*.rb"]
  end
end

desc "Compile the drivers in test/spinel with Spinel and list widened slots"
task :spinel do
  ruby "test/spinel/report.rb"
end

task default: :test

desc "Check Ruby syntax, trailing whitespace and the parser rules in lib/"
task :lint do
  require "ripper"

  issues = []
  files = FileList["Rakefile", "*.gemspec", "exe/*", "{lib,test}/**/*.rb"]
  files.each do |path|
    source = File.read(path)
    issues << "#{path} has invalid Ruby syntax" unless Ripper.sexp(source)
    source.each_line.with_index(1) do |line, number|
      issues << "#{path}:#{number} has trailing whitespace" if line.chomp.end_with?(" ", "\t")
    end
    next unless path.start_with?("lib/")

    Ripper.lex(source).each do |position, type, _token, _state|
      issues << "#{path}:#{position.first} uses a regular expression" if type == :on_regexp_beg
    end
  end
  abort issues.join("\n") unless issues.empty?
end
