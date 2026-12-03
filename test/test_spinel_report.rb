require "test_helper"
require "fileutils"
require "open3"
require "tmpdir"

class TestSpinelReport < Minitest::Test
  def test_driver_exit_status_and_baseline
    Dir.mktmpdir do |dir|
      target = File.join(dir, "test/spinel")
      FileUtils.mkdir_p(target)
      report = File.join(target, "report.rb")
      FileUtils.cp(File.join(__dir__, "spinel/report.rb"), report)
      compiler = File.join(dir, "compiler")
      File.write(compiler, <<~CODE)
        #!#{RbConfig.ruby}
        exit 0 if ARGV == ["-v"]
        File.write(ARGV.last, "#!#{RbConfig.ruby}\\nputs 1\\nexit 2\\n")
        File.chmod(0o755, ARGV.last)
      CODE
      File.chmod(0o755, compiler)
      driver = File.join(target, "query.rb")
      File.write(driver, "puts 1")
      output, status = Open3.capture2e({ "SPINEL" => compiler }, RbConfig.ruby, report)
      refute status.success?
      assert_includes output, "Spinel driver failed"
      File.write(driver, "puts 1\nexit 2")
      output, status = Open3.capture2e({ "SPINEL" => compiler }, RbConfig.ruby, report)
      refute status.success?
      assert_includes output, "CRuby driver failed"
      File.rename(driver, File.join(target, "unlisted.rb"))
      output, status = Open3.capture2e({ "SPINEL" => compiler }, RbConfig.ruby, report)
      refute status.success?
      assert_includes output, "missing widened baseline"
      _, status = Open3.capture2e({ "SPINEL" => File.join(dir, "missing") }, RbConfig.ruby, report)
      refute status.success?
    end
  end
end
