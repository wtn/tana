require "test_helper"
require "tana/server"
require "open3"

# GRPC_INTEROP_CLIENT points to the grpc-go interop/client executable.
# The fixture implements the uncompressed messages of these six cases.
class TestGrpc < Minitest::Test
  class Service
    def varint(n)
      bytes = +"".b
      while n >= 128
        bytes << (128 | (n & 127))
        n >>= 7
      end
      bytes << n
    end

    def payload(size)
      body = "\x12".b + varint(size) + ("\0" * size)
      "\x0a".b + varint(body.bytesize) + body
    end

    def send_message(response, message)
      response.write([0, message.bytesize].pack("CN") + message)
    end

    def messages(request)
      buffer = +"".b
      request.body.each do |chunk|
        buffer << chunk
        while buffer.bytesize >= 5
          flag, length = buffer.unpack("CN")
          raise "compressed message" unless flag.zero?
          break if buffer.bytesize < length + 5

          buffer.slice!(0, 5)
          yield buffer.slice!(0, length)
        end
      end
      raise "incomplete message" unless buffer.empty?
    end

    def call(request, response)
      response["content-type"] = "application/grpc"
      sizes = [31_415, 9, 2653, 58_979]
      inputs = [27_182, 8, 1828, 45_904]
      method = request.path.split("/").last
      total = 0
      messages(request) do |message|
        case method
        when "EmptyCall"
          raise "expected empty message" unless message.empty?
          send_message(response, "")
        when "UnaryCall"
          raise "short unary body" unless message.end_with?("\0" * 271_828)
          send_message(response, payload(314_159))
        when "StreamingInputCall"
          size = inputs.shift
          raise "unexpected input" unless message == payload(size)
          total += size
        when "StreamingOutputCall"
          sizes.each { |size| send_message(response, payload(size)) }
        when "FullDuplexCall"
          raise "short input" unless message.end_with?("\0" * inputs.shift)
          send_message(response, payload(sizes.shift))
        else
          raise "unexpected method"
        end
      end
      send_message(response, "\x08".b + varint(total)) if method == "StreamingInputCall"
      response.trailers.add("grpc-status", "0")
      response.finish
    end
  end

  def test_grpc_go
    executable = ENV["GRPC_INTEROP_CLIENT"]
    skip "set GRPC_INTEROP_CLIENT to grpc-go interop/client" unless executable

    config = Tana::Server::Config.new
    config.body_buffer_limit = 0
    config.initial_window_size = 32_768
    server = Tana::Server.new(Service.new, config)
    port = server.listen_tcp("127.0.0.1", 0)
    server.start
    %w[empty_unary large_unary client_streaming server_streaming empty_stream ping_pong].each do |scenario|
      output, status = Open3.capture2e(executable, "-server_host=127.0.0.1", "-server_port=#{port}", "-test_case=#{scenario}")
      assert_predicate status, :success?, "#{scenario}\n#{output}"
    end
  ensure
    server&.stop
  end
end
