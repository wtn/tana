$LOAD_PATH.unshift File.expand_path("../lib", __dir__)

require "minitest/autorun"

module TanaTest
  module BufferWarning
    def warn(message, **options)
      return if options[:category] == :experimental && message.include?("warning: IO::Buffer is experimental")

      super
    end
  end

  Warning.extend(BufferWarning) unless ENV["TANA_TEST_VERBOSE"]

  CAPTURES = File.expand_path("captures/data", __dir__)

  def wait_until(timeout: 5)
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + timeout
    until yield
      flunk "timed out waiting at #{caller(1, 1).first}" if Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline
      sleep 0.01
    end
  end

  def free_port
    TCPServer.open("127.0.0.1", 0) { |server| server.local_address.ip_port }
  end

  def hex(text)
    [text.delete(" \n")].pack("H*")
  end

  def unhex(bytes)
    bytes.unpack1("H*")
  end

  def binary(text)
    String.new(text, encoding: Encoding::BINARY)
  end

  def assert_rule(rule, &block)
    error = assert_raises(Tana::Error, &block)
    assert_equal rule, error.rule
    error
  end
end
