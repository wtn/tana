require "support/nginx_helper"
require "support/tls_helper"
require "fileutils"
require "open3"
require "tmpdir"

module FrameworkTest
  include NginxTest
  include TLSTest

  ROOT = File.expand_path("../..", __dir__)
  FIXTURES = File.join(__dir__, "../integration/frameworks")
  FRAMEWORKS = %w[rack rails sinatra grape hanami].freeze

  def setup
    @dir = Dir.mktmpdir("tana-framework", "/tmp")
    @spool = File.join(@dir, "spool")
    Dir.mkdir(@spool)
    @log = File.join(@dir, "server.log")
    @port = free_port
    @store = OpenSSL::X509::Store.new
    @store.add_cert(certificates[:ca])
  end

  def teardown
    [@nginx, @pid].compact.each do |pid|
      Process.kill("TERM", pid)
      Process.wait(pid)
    rescue Errno::ESRCH, Errno::ECHILD
      nil
    end
    FileUtils.remove_entry(@dir)
  end

  def start_app(framework, mode, tls, cluster: false)
    @framework = framework
    @cluster = cluster
    @tls = tls
    FileUtils.cp(File.join(FIXTURES, "config.ru"), @dir)
    FileUtils.cp(File.join(FIXTURES, "#{framework}.rb"), File.join(@dir, "app.rb"))
    env = local_bundle(@dir, File.join(FIXTURES, "#{framework}.gemfile"))
    args = [RbConfig.ruby, "-rbundler/setup", "-I", File.join(ROOT, "lib"), File.join(ROOT, "exe/tana"),
            "serve", "config.ru", "--port", @port.to_s, "--h1"]
    args << "--lint"
    args << "--reactor" if mode == "reactor"
    if tls
      File.write(File.join(@dir, "cert.pem"), certificates[:chain])
      File.write(File.join(@dir, "key.pem"), certificates[:key])
      args.concat(%w[--h2 --tls-cert cert.pem --tls-key key.pem])
    else
      args << "--h2c"
    end
    args.concat(%w[--workers 2 --trust-proxy 127.0.0.1 --proxy-header x-forwarded-for --proxy-scheme]) if cluster
    @pid = Process.spawn(env, *args, chdir: @dir, out: @log, err: [:child, :out])
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 20
    loop do
      if Process.waitpid(@pid, Process::WNOHANG)
        @pid = nil
        flunk File.read(@log)
      end
      TCPSocket.open("127.0.0.1", @port, &:close)
      break
    rescue Errno::ECONNREFUSED
      flunk File.read(@log) if Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline
      sleep 0.05
    end
  end

  def local_bundle(dir, source)
    gemfile = File.join(dir, "Gemfile")
    FileUtils.cp(source, gemfile)
    env = ENV.keys.grep(/\A(?:BUNDLE|RUBYOPT|RUBYLIB)/).to_h { |key| [key, nil] }
    env.merge!("BUNDLE_GEMFILE" => gemfile, "RACK_ENV" => "test", "RAILS_ENV" => "test", "HANAMI_ENV" => "test")
    env["TMPDIR"] = @spool
    env["GEM_PATH"] = [File.join(ROOT, "tmp/frameworks/gems"), *Gem.path].join(File::PATH_SEPARATOR)
    output, status = Open3.capture2e(env, RbConfig.ruby, "-S", "bundle", "lock", "--local", chdir: dir)
    skip "#{File.basename(source)} dependencies unavailable. Run rake frameworks:install.\n#{output}" if status.exitstatus == 7
    assert_predicate status, :success?, output
    env
  end
end
