require "open3"

module RailsTest
  def generate_rails_app(directory, *flags, version: nil)
    rails = ["rails"]
    rails << "_#{version}_" if version
    env = self.class::UNBUNDLED
    skip "Rails #{version} unavailable" unless system(env, *rails, "-v", out: File::NULL, err: File::NULL)

    output, status = Open3.capture2e(env, *rails, "new", directory, *flags, chdir: @dir)
    assert_predicate status, :success?, output
    @app = File.join(@dir, directory)
    output, status = Open3.capture2e(env, "bundle", "install", "--local", chdir: @app)
    skip "offline Rails bundle unavailable: #{output.lines.last}" if status.exitstatus == 7
    assert_predicate status, :success?, output
  end
end
