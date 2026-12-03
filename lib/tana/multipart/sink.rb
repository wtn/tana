module Tana
  class Multipart
    # The calls that Tana::Multipart makes for each part. A sink is a
    # subclass that overrides the three methods.
    class Sink
      #: (String, String?, String?) -> void
      def part(name, filename, content_type)
        nil
      end

      #: (String) -> void
      def data(bytes)
        nil
      end

      #: () -> void
      def part_end
        nil
      end

      # Releases what the sink holds. Called at the end of the request
      # for a sink passed to Tana::Request#form.
      #: () -> void
      def close
        nil
      end
    end
  end
end
