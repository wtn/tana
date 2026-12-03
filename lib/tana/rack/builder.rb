module Tana
  module Rack
    # Routes requests across path (and optional host) prefixes for
    # Tana::Rack::Builder#map without regular expressions.
    class URLMap
      PATH_INFO = "PATH_INFO".freeze
      SCRIPT_NAME = "SCRIPT_NAME".freeze
      HTTP_HOST = "HTTP_HOST".freeze
      SERVER_NAME = "SERVER_NAME".freeze
      SERVER_PORT = "SERVER_PORT".freeze
      SLASH = "/".freeze
      HTTP_PREFIX = "http://".freeze
      HTTPS_PREFIX = "https://".freeze

      def initialize(map = {})
        remap(map)
      end

      def remap(map)
        @known_hosts = {}
        entries = map.map do |location, app|
          host = nil
          if location.start_with?(HTTP_PREFIX)
            host, location = split_host(location.delete_prefix(HTTP_PREFIX))
          elsif location.start_with?(HTTPS_PREFIX)
            host, location = split_host(location.delete_prefix(HTTPS_PREFIX))
          end
          @known_hosts[host] = true if host

          raise ArgumentError, "paths need to start with /" unless location.start_with?(SLASH)

          location = location.chomp(SLASH)
          [host, location, app]
        end
        @mapping = entries.sort_by do |host, location, _app|
          [host ? -host.bytesize : Float::INFINITY, -location.bytesize]
        end
      end

      def call(env)
        path = env[PATH_INFO]
        script_name = env[SCRIPT_NAME]
        http_host = env[HTTP_HOST]
        server_name = env[SERVER_NAME]
        server_port = env[SERVER_PORT]

        same_server = casecmp?(http_host, server_name) ||
                      (server_port && casecmp?(http_host, "#{server_name}:#{server_port}"))
        host_known = @known_hosts.key?(http_host)

        path_str = path.to_s
        @mapping.each do |host, location, app|
          unless casecmp?(http_host, host) ||
                 casecmp?(server_name, host) ||
                 (!host && (same_server || !host_known))
            next
          end

          rest = match_prefix(location, path_str)
          next if rest.nil?

          env[SCRIPT_NAME] = "#{script_name}#{location}"
          env[PATH_INFO] = rest
          return app.call(env)
        end

        [404, { "content-type" => "text/plain", "x-cascade" => "pass" }, ["Not Found: #{path}"]]
      ensure
        env[PATH_INFO] = path
        env[SCRIPT_NAME] = script_name
      end

      private

      def split_host(rest)
        slash = rest.index(SLASH)
        return [rest, ""] unless slash

        [rest.byteslice(0, slash), rest.byteslice(slash, rest.bytesize - slash)]
      end

      def match_prefix(location, path)
        loc_len = location.bytesize
        path_len = path.bytesize
        li = 0
        pi = 0
        while li < loc_len
          lb = location.getbyte(li)
          if lb == 0x2f
            return nil unless pi < path_len && path.getbyte(pi) == 0x2f

            li += 1
            pi += 1
            if li == loc_len || location.getbyte(li) != 0x2f
              pi += 1 while pi < path_len && path.getbyte(pi) == 0x2f
            end
          else
            return nil unless pi < path_len && path.getbyte(pi) == lb

            li += 1
            pi += 1
          end
        end
        return nil unless pi == path_len || path.getbyte(pi) == 0x2f

        path.byteslice(pi, path_len - pi)
      end

      def casecmp?(left, right)
        return true if left == right
        return false if left.nil? || right.nil?

        left.casecmp?(right)
      end
    end

    # Clean-room .ru builder supporting use, run, map, warmup, and
    # freeze_app without requiring the rack gem.
    class Builder
      BINDING = TOPLEVEL_BINDING.eval("->(builder) { builder.instance_eval { binding } }")
      UTF8_BOM = "\uFEFF".freeze
      BINARY_BOM = "\xEF\xBB\xBF".b.freeze
      MAGIC_COMMENT = "#\\".freeze
      NL_MAGIC_COMMENT = "\n#\\".freeze
      END_MARKER = "__END__".freeze
      NL_END_MARKER = "\n__END__".freeze

      attr_reader :options

      def self.parse_file(path, **options)
        if path.end_with?(".ru")
          load_file(path, **options)
        else
          require path
          const_name = File.basename(path, ".rb").split("_").map(&:capitalize).join
          Object.const_get(const_name)
        end
      end

      def self.load_file(path, **options)
        config = strip_end_section(strip_bom(File.read(path)))
        if has_option_comment?(config)
          raise "Parsing options from the first comment line is no longer supported: #{path}"
        end

        new_from_string(config, path, **options)
      end

      def self.new_from_string(builder_script, path = "(rackup)", **options)
        builder = new(**options)
        eval(builder_script, BINDING.call(builder), path, 1)
        builder.to_app
      end

      def self.app(default_app = nil, &block)
        new(default_app, &block).to_app
      end

      def self.strip_bom(text)
        if text.encoding == Encoding::UTF_8
          text.delete_prefix(UTF8_BOM)
        elsif text.b.start_with?(BINARY_BOM)
          text.byteslice(3, text.bytesize - 3)
        else
          text
        end
      end

      def self.strip_end_section(text)
        if text == END_MARKER || text.start_with?("__END__\n", "__END__\r\n")
          return ""
        end

        offset = 0
        while (pos = text.byteindex(NL_END_MARKER, offset))
          after = pos + NL_END_MARKER.bytesize
          if after == text.bytesize || text.getbyte(after) == 0x0a ||
             (text.getbyte(after) == 0x0d && text.getbyte(after + 1) == 0x0a)
            return text.byteslice(0, pos + 1)
          end

          offset = after
        end
        text
      end

      def self.has_option_comment?(text)
        text.start_with?(MAGIC_COMMENT) || text.include?(NL_MAGIC_COMMENT)
      end

      def initialize(default_app = nil, **options, &block)
        @use = []
        @map = nil
        @run = default_app
        @warmup = nil
        @freeze_app = false
        @options = options
        instance_eval(&block) if block_given?
      end

      def use(middleware, *args, **kwargs, &block)
        if @map
          mapping = @map
          @map = nil
          @use << ->(app) { generate_map(app, mapping) }
        end
        @use << ->(app) { middleware.new(app, *args, **kwargs, &block) }
        nil
      end

      def run(app = nil, &block)
        raise ArgumentError, "Both app and block given!" if app && block_given?

        @run = app || block
        nil
      end

      def warmup(callable = nil, &block)
        @warmup = callable || block
      end

      def map(path, &block)
        @map ||= {}
        @map[path] = block
        nil
      end

      def freeze_app
        @freeze_app = true
      end

      def to_app
        app = @map ? generate_map(@run, @map) : @run
        raise "missing run or map statement" unless app

        app.freeze if @freeze_app
        @use.reverse_each do |entry|
          app = entry.call(app)
          app.freeze if @freeze_app
        end
        @warmup&.call(app)
        app
      end

      def call(env)
        to_app.call(env)
      end

      private

      def generate_map(default_app, mapping)
        mapped = default_app ? { "/" => default_app } : {}
        mapping.each { |route, block| mapped[route] = self.class.new(default_app, &block).to_app }
        URLMap.new(mapped)
      end
    end
  end
end
