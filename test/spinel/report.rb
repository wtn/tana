# Compiles each driver in test/spinel with Spinel, checks widened slots
# under lib/ against the ratchet baseline below, and compares the output
# of the compiled driver with the output under CRuby.
#
#   ruby test/spinel/report.rb [driver ...]
#
# Exits 1 when a driver fails to compile, its output differs from CRuby,
# or a new widened slot under lib/ appears outside WIDENED_BASELINE.

require "fileutils"
require "open3"
require "rbconfig"

ROOT = File.expand_path("../..", __dir__)
LIB = File.join(ROOT, "lib")
BUILD = File.join(ROOT, "tmp", "spinel")
SPINEL = ENV.fetch("SPINEL", "spinel")

# Expected widened slots per driver (file + message, line-number independent).
# Adding a new widened slot fails the run; eliminating one prints a notice so
# this baseline can be ratcheted down.
COMMON_SERVER_WIDENED = [
  "lib/tana/server.rb: parameter `error` of `error` widened to untyped (boxed poly slow path)",
].freeze

CLIENT_WIDENED = [
  "lib/tana/client.rb: parameter `fields` of `request` widened to untyped (boxed poly slow path)",
  "lib/tana/client.rb: parameter `pairs` of `send_headers` widened to untyped (boxed poly slow path)",
].freeze

WIDENED_BASELINE = {
  "codec" => [],
  "cookie" => [],
  "engine" => [],
  "field_value" => [],
  "fuzz" => [],
  "http1" => [],
  "interface" => [],
  "multipart" => [],
  "networks" => [],
  "query" => [],
  "send_file" => [],
  "server" => COMMON_SERVER_WIDENED,
  "server_both" => COMMON_SERVER_WIDENED + CLIENT_WIDENED,
  "server_http1" => COMMON_SERVER_WIDENED + CLIENT_WIDENED,
  "server_send_file" => COMMON_SERVER_WIDENED,
  "server_stress" => COMMON_SERVER_WIDENED + CLIENT_WIDENED,
  "server_tls" => COMMON_SERVER_WIDENED + [
    "lib/tana/server/session.rb: parameter `io` of `initialize` widened to untyped (boxed poly slow path)",
    "lib/tana/server.rb: parameter `io` of `accepted` widened to untyped (boxed poly slow path)",
    "lib/tana/server.rb: parameter `io` of `http1` widened to untyped (boxed poly slow path)",
    "lib/tana/server.rb: parameter `io` of `http2_required` widened to untyped (boxed poly slow path)",
    "lib/tana/server.rb: parameter `io` of `refuse_first_line` widened to untyped (boxed poly slow path)",
    "lib/tana/server.rb: parameter `io` of `unsent` widened to untyped (boxed poly slow path)",
    "lib/tana/server.rb: parameter `io` of `wait_sent` widened to untyped (boxed poly slow path)",
    "lib/tana/server.rb: parameter `io` of `linger` widened to untyped (boxed poly slow path)",
    "lib/tana/server/proxy_v2.rb: parameter `io` of `read` widened to untyped (boxed poly slow path)",
    "lib/tana/server/proxy_v2.rb: parameter `io` of `read_exact` widened to untyped (boxed poly slow path)",
    "lib/tana/server/tls/socket.rb: parameter `raw` of `initialize` widened to untyped (boxed poly slow path)",
    "lib/tana/server/tls/socket.rb: the return of `read_nonblock` widened to untyped (boxed poly slow path)",
    "lib/tana/server/tls/socket.rb: the return of `write_nonblock` widened to untyped (boxed poly slow path)",
    "lib/tana/server/tls/socket.rb: the return of `to_io` widened to untyped (boxed poly slow path)",
    "lib/tana/server/tls/listener.rb: parameter `raw` of `handshake` widened to untyped (boxed poly slow path)",
    "lib/tana/server/tls/listener.rb: parameter `raw` of `finish` widened to untyped (boxed poly slow path)",
    "lib/tana/server/tls.rb: parameter `hosts` of `sni` widened to untyped (boxed poly slow path)",
    # Reached since Spinel's SSLContext has servername_cb=, so sni runs
    # to the end.
    "lib/tana/server/tls.rb: the return of `pins` widened to untyped (boxed poly slow path)",
    "lib/tana/server/tls.rb: parameter `protocol` of `alpn` widened to untyped (boxed poly slow path)",
    "lib/tana/server/tls.rb: parameter `protocol` of `context` widened to untyped (boxed poly slow path)",
  ],
  "server_upgrade" => COMMON_SERVER_WIDENED,
  "sse" => [],
  "websocket" => [],
  "websocket_connection" => [],
}.freeze

def normalize_slot(slot)
  slot.sub(/\A([^:]+):\d+: /, '\1: ')
end

# A widened return of a method annotated `-> void` or
# `# @rbs return: void` is an unused value.
def void_return?(file, line)
  lines = File.readlines(file)
  (line - 2).downto(0) do |i|
    text = lines[i].strip
    return text.end_with?("-> void") if text.start_with?("#:")
    return true if text == "# @rbs return: void"
    return false unless text.start_with?("#")
  end
  false
end

def widened(stderr)
  slots = []
  stderr.each_line do |line|
    match = line.match(/\Aspinel: (#{Regexp.escape(LIB)}\S+?):(\d+):\d+: warning: (.*)\n?\z/)
    next unless match
    next if match[3].start_with?("the return of") && void_return?(match[1], match[2].to_i)

    slots << "#{match[1].delete_prefix("#{ROOT}/")}:#{match[2]}: #{match[3]}"
  end
  slots.uniq
end

unless system(SPINEL, "-v", out: File::NULL, err: File::NULL)
  puts "spinel is not installed (set SPINEL to the compiler path); nothing was checked"
  exit 1
end

drivers = ARGV.empty? ? Dir.glob(File.join(__dir__, "*.rb")).sort - [File.join(__dir__, "report.rb")] : ARGV.map { |name| File.expand_path(name) }
FileUtils.mkdir_p(BUILD)
failed = false
puts "compiler: #{IO.popen([SPINEL, "-v"], &:read).strip}"
drivers.each do |driver|
  name = File.basename(driver, ".rb")
  unless WIDENED_BASELINE.key?(name)
    puts "#{name}: missing widened baseline"
    failed = true
    next
  end
  binary = File.join(BUILD, name)
  # IO::Buffer emits an experimental warning on CRuby.
  expected, cruby_status = Open3.capture2e(RbConfig.ruby, "-W:no-experimental", "-I", LIB, driver)
  unless cruby_status.success?
    puts "#{name}: CRuby driver failed (#{cruby_status})", expected
    failed = true
    next
  end
  _, stderr, status = Open3.capture3(SPINEL, "-I", LIB, "--warn-widen", driver, "-o", binary)
  unless status.success?
    puts "#{name}: compile failed"
    puts stderr.lines.reject { |line| line.include?("warning:") || line.include?("note:") }.join
    failed = true
    next
  end

  slots = widened(stderr)
  actual, spinel_status = Open3.capture2e(binary)
  unless spinel_status.success?
    puts "#{name}: Spinel driver failed (#{spinel_status})", actual
    failed = true
    next
  end
  same = actual == expected
  failed = true unless same
  puts "#{name}: compiled, #{slots.length} widened slots under lib/, output #{same ? "equal to" : "differs from"} CRuby"
  slots.each { |slot| puts "  #{slot}" }
  expected_slots = WIDENED_BASELINE.fetch(name)
  normalized = slots.map { |slot| normalize_slot(slot) }
  regressions = normalized - expected_slots
  improvements = expected_slots - normalized
  unless regressions.empty?
    failed = true
    regressions.each { |slot| puts "  NEW widened slot: #{slot}" }
  end
  improvements.each { |slot| puts "  REMOVED widened slot (tighten baseline): #{slot}" }
  next if same

  File.write("#{binary}.cruby", expected)
  File.write("#{binary}.out", actual)
  puts "  outputs: #{binary}.cruby and #{binary}.out"
  puts "  CRuby:", expected, "  Spinel:", actual
end
exit(failed ? 1 : 0)
