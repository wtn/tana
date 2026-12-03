require "open3"

module RailsTest
  def generate_rails_app(directory, *flags, version: nil, path: nil)
    env = self.class::UNBUNDLED
    if path
      path = File.expand_path(path)
      exe = File.join(path, "railties/exe/rails")
      skip "Rails checkout #{path} unavailable" unless File.file?(exe) && system(env, RbConfig.ruby, exe, "-v", out: File::NULL, err: File::NULL)

      rails = [RbConfig.ruby, exe]
      flags = ["--dev", *flags]
    else
      rails = ["rails"]
      rails << "_#{version}_" if version
      skip "Rails #{version} unavailable" unless system(env, *rails, "-v", out: File::NULL, err: File::NULL)
    end

    output, status = Open3.capture2e(env, *rails, "new", directory, *flags, chdir: @dir)
    assert_predicate status, :success?, output
    @app = File.join(@dir, directory)
    output, status = Open3.capture2e(env, "bundle", "install", "--local", chdir: @app)
    skip "offline Rails bundle unavailable: #{output.lines.last}" if status.exitstatus == 7
    assert_predicate status, :success?, output
  end
end
