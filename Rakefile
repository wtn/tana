require "bundler/gem_tasks"
require "minitest/test_task"

UNIT = ["test/test_*.rb", "test/{field_value,http1,http2,websocket,server}/**/test_*.rb"].freeze
CLI_TESTS = ["test/cli/test_*.rb"].freeze
INTEGRATION = {
  soak: %w[test/integration/test_soak.rb],
  proxies: %w[test/integration/test_server_proxies.rb test/integration/test_hijack_proxies.rb test/integration/test_client_nginx.rb test/integration/test_tls.rb test/integration/test_live_proxies.rb],
  interop: %w[test/integration/test_interop.rb test/integration/test_grpc.rb],
  throughput: %w[test/integration/test_throughput.rb],
  clients: %w[test/integration/test_framework_clients.rb],
  frameworks: %w[test/integration/test_frameworks.rb],
  rails: %w[test/integration/test_rails.rb test/integration/test_rails_active_record.rb test/integration/test_rails_production.rb test/integration/test_action_cable.rb],
  h2spec: %w[test/integration/test_h2spec.rb],
  autobahn: %w[test/integration/test_autobahn.rb],
  rack_proof: %w[test/integration/test_rack_proof.rb test/integration/test_rack_proof_http1.rb],
}.freeze

# Keep the longer CLI workloads and full mutation runs in test:all.
Minitest::TestTask.create(:test) do |task|
  task.test_prelude = "TANA_FUZZ_ROUNDS = 500"
  task.test_globs = UNIT
end

namespace :test do
  Minitest::TestTask.create(:cli) do |task|
    task.test_globs = CLI_TESTS
  end

  Minitest::TestTask.create(:fuzz) do |task|
    task.test_globs = ["test/test_fuzz.rb"]
  end

  Minitest::TestTask.create(:browsers) do |task|
    task.test_globs = ["test/browsers/test_browsers.rb"]
  end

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
    task.test_globs = [*UNIT, *CLI_TESTS, "test/integration/test_*.rb"]
  end
end

namespace :frameworks do
  desc "Install the integration app dependencies under tmp/frameworks/gems"
  task :install do
    require "tmpdir"

    home = File.expand_path("tmp/frameworks/gems")
    FileUtils.mkdir_p(home)
    Bundler.with_unbundled_env do
      env = {
        "GEM_HOME" => home,
        "GEM_PATH" => [home, *Gem.path].join(File::PATH_SEPARATOR),
        "BUNDLE_PATH__SYSTEM" => "true",
        "BUNDLE_IGNORE_CONFIG" => "true",
      }
      Dir.glob("test/integration/{frameworks,clients}/*.gemfile").each do |file|
        Dir.mktmpdir("tana-bundle") do |dir|
          FileUtils.cp(file, File.join(dir, "Gemfile"))
          puts "Resolving #{file}"
          command = [RbConfig.ruby, "-S", "bundle", "install"]
          next if system(env, *command, "--local", chdir: dir, out: File::NULL, err: File::NULL)

          system(env, *command, chdir: dir, exception: true)
        end
      end
    end
  end
end

desc "Compile the drivers in test/spinel with Spinel and list widened slots"
task :spinel do
  ruby "test/spinel/report.rb"
end

desc "Run the TLS cluster soak with live operations"
task :soak do
  ruby "bench/soak.rb"
end

task default: :test

desc "Check Ruby syntax, trailing whitespace and the parser rules in lib/"
task :lint do
  require "ripper"

  issues = []
  files = FileList["Rakefile", "*.gemspec", "exe/*", "{lib,test}/**/*.rb", "test/integration/{frameworks,clients}/*.{gemfile,ru}"]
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
