require "tana/http2/frame"

module Tana
  class Server
    module OutputBudget
      private

      # Reserve framing space at the smallest peer frame size.
      # @rbs return: Integer
      def data_budget(transport)
        used = @engine.output_size
        room = @config.output_high_water - used
        limit = @config.stream_output_budget
        if limit > 0
          left = limit - transport.output_bytes
          room = left if left < room
        end
        header = HTTP2::Frame::HEADER_SIZE
        return used == 0 ? 1 : 0 if room <= header

        frame = HTTP2::Frame::MIN_FRAME_SIZE + header
        full = room / frame
        tail = room % frame
        full * HTTP2::Frame::MIN_FRAME_SIZE + (tail > header ? tail - header : 0)
      end

      # @rbs return: bool
      def output_full?(transport)
        data_budget(transport) == 0
      end
    end
  end
end
