require "zlib"
require "tana/server/response_proxy"

module Tana
  class Server
    # Native Tana app wrapper adding opt-in on-the-fly gzip compression
    # for buffered responses above min_size with compressible media types.
    class Compress
      DEFAULT_MIN_SIZE = 1024
      ACCEPT_ENCODING = "accept-encoding".freeze
      CONTENT_TYPE = "content-type".freeze
      CONTENT_ENCODING = "content-encoding".freeze
      CACHE_CONTROL = "cache-control".freeze
      ETAG = "etag".freeze
      VARY = "vary".freeze
      GZIP = "gzip".freeze
      IDENTITY = "identity".freeze
      HEAD = "HEAD".freeze

      COMPRESSIBLE_TYPES = [
        "application/json",
        "application/javascript",
        "application/ecmascript",
        "application/xml",
        "application/xhtml+xml",
        "application/rss+xml",
        "application/atom+xml",
        "application/wasm",
        "application/x-javascript",
        "image/svg+xml",
      ].freeze

      # Delegates to Tana::Response while gzipping Response#deliver bodies
      # that meet status, media type, header, and size criteria.
      class ProxyResponse
        include ResponseProxy

        def initialize(response, min_size, gzip_allowed:)
          @response = response
          @min_size = min_size
          @gzip_allowed = gzip_allowed
        end

        def deliver(body)
          if compressible_response?(body)
            merge_vary
            if @gzip_allowed
              compressed = Zlib.gzip(body, level: Zlib::BEST_SPEED)
              if compressed.bytesize < body.bytesize
                @response[CONTENT_ENCODING] = GZIP
                weaken_etag
                @response.deliver(compressed)
                return
              end
            end
          end
          @response.deliver(body)
        end

        private

        def compressible_response?(body)
          status = @response.status
          return false if status < 200 || status == 204 || status == 205 || status == 206 || status == 304
          return false if body.bytesize < @min_size
          return false unless @response[CONTENT_ENCODING].nil?

          cc = @response[CACHE_CONTROL]
          return false if cc && cc.downcase.include?("no-transform")

          Compress.compressible?(@response[CONTENT_TYPE])
        end

        def merge_vary
          existing = @response[VARY]
          if existing.nil? || existing.empty?
            @response[VARY] = ACCEPT_ENCODING
          else
            lower = existing.downcase
            unless lower == "*" || lower.split(",").any? { |tok| tok.strip == ACCEPT_ENCODING }
              @response[VARY] = "#{existing}, #{ACCEPT_ENCODING}"
            end
          end
        end

        def weaken_etag
          etag = @response[ETAG]
          return if etag.nil? || etag.empty?
          return if etag.start_with?("W/") || etag.start_with?("w/")

          @response[ETAG] = "W/#{etag}"
        end
      end

      # Returns true when the Accept-Encoding header permits encoding
      # (respecting explicit q=0 refusals over wildcard *).
      def self.accepts_encoding?(fields, encoding)
        target = encoding.downcase
        header = fields[ACCEPT_ENCODING]
        return target == IDENTITY if header.nil? || header.empty?

        target_q = -1.0
        star_q = -1.0
        header.split(",").each do |part|
          item = part.strip
          next if item.empty?

          semi = item.index(";")
          token = (semi ? item.byteslice(0, semi) : item).strip.downcase
          q = 1.0
          if semi
            params = item.byteslice(semi + 1, item.bytesize - semi - 1)
            params.split(";").each do |param|
              kv = param.strip.downcase
              next unless kv.start_with?("q=")

              q = kv.byteslice(2, kv.bytesize - 2).to_f
            end
          end
          if token == target
            target_q = q
          elsif token == "*"
            star_q = q
          end
        end
        return target_q > 0.0 if target_q >= 0.0
        return star_q > 0.0 if star_q >= 0.0

        target == IDENTITY
      end

      def self.accepts_gzip?(fields)
        accepts_encoding?(fields, GZIP)
      end

      def self.compressible?(content_type)
        return false if content_type.nil? || content_type.empty?

        semi = content_type.index(";")
        media = (semi ? content_type.byteslice(0, semi) : content_type).strip.downcase
        return true if media.start_with?("text/")
        return true if media.end_with?("+json") || media.end_with?("+xml")

        COMPRESSIBLE_TYPES.include?(media)
      end

      def initialize(app, min_size: DEFAULT_MIN_SIZE)
        @app = app
        @min_size = min_size
      end

      def call(request, response)
        if !request.websocket? && request.request_method != HEAD
          @app.call(request, ProxyResponse.new(response, @min_size, gzip_allowed: Compress.accepts_gzip?(request.fields)))
        else
          @app.call(request, response)
        end
      end
    end
  end
end
