require "tana/percent"
require "tana/send_file"
require "tana/server/compress"
require "tana/server/response_proxy"

module Tana
  class Server
    # Server-layer static file serving (--public), X-Sendfile acceleration,
    # and bounded in-memory LRU caching for Cache-Control: public responses.
    class Static
      GET = "GET".freeze
      HEAD = "HEAD".freeze
      X_SENDFILE = "x-sendfile".freeze
      CONTENT_TYPE = "content-type".freeze
      CONTENT_LENGTH = "content-length".freeze
      CONTENT_ENCODING = "content-encoding".freeze
      CACHE_CONTROL = "cache-control".freeze
      SET_COOKIE = "set-cookie".freeze
      ETAG = "etag".freeze
      IF_NONE_MATCH = "if-none-match".freeze
      AUTHORIZATION = "authorization".freeze
      RANGE = "range".freeze
      PRAGMA = "pragma".freeze
      ACCEPT_ENCODING = "accept-encoding".freeze
      VARY = "vary".freeze
      OPTIONS = "OPTIONS".freeze
      NOT_MODIFIED_HEADERS = ["cache-control", "vary", "etag", "expires", "content-location"].freeze
      # What the app sent for a file that can not be served.
      FILE_HEADERS = [
        "cache-control", "etag", "expires", "last-modified", "content-type", "content-encoding", "content-disposition",
      ].freeze
      # A longer request Cache-Control bypasses the cache.
      MAX_CACHE_CONTROL = 1024
      DEFAULT_MIME = "application/octet-stream".freeze

      MIME_TYPES = {
        ".html" => "text/html; charset=utf-8",
        ".htm" => "text/html; charset=utf-8",
        ".css" => "text/css; charset=utf-8",
        ".js" => "text/javascript; charset=utf-8",
        ".mjs" => "text/javascript; charset=utf-8",
        ".json" => "application/json; charset=utf-8",
        ".xml" => "application/xml; charset=utf-8",
        ".txt" => "text/plain; charset=utf-8",
        ".csv" => "text/csv; charset=utf-8",
        ".svg" => "image/svg+xml",
        ".png" => "image/png",
        ".jpg" => "image/jpeg",
        ".jpeg" => "image/jpeg",
        ".gif" => "image/gif",
        ".webp" => "image/webp",
        ".avif" => "image/avif",
        ".ico" => "image/x-icon",
        ".woff" => "font/woff",
        ".woff2" => "font/woff2",
        ".ttf" => "font/ttf",
        ".otf" => "font/otf",
        ".mp4" => "video/mp4",
        ".mp3" => "audio/mpeg",
        ".pdf" => "application/pdf",
        ".wasm" => "application/wasm",
        ".map" => "application/json",
      }.freeze

      # Thread-safe bounded LRU cache for Cache-Control: public responses,
      # keyed by origin + target with Vary variant matching and full
      # key/header/body byte accounting.
      class AssetCache
        # The objects of an entry, and of each header or Vary pair.
        ENTRY_OVERHEAD = 700
        PAIR_OVERHEAD = 120
        MAX_ENTRY_CAP = 1_048_576

        Entry = Struct.new(
          :base_key,
          :full_key,
          :status,
          :headers,
          :body,
          :etag,
          :encoding_bit,
          :vary_pairs,
          :enc_signature,
          :expires_at,
          :cost,
        )

        MAX_VARIANTS = 32

        def initialize(max_bytes)
          @max_bytes = max_bytes
          @max_entry_bytes = [max_bytes, MAX_ENTRY_CAP].min
          @total_bytes = 0
          @lru = {}
          @by_base = {}
          @mutex = Mutex.new
        end

        def fetch(base_key, request)
          now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
          @mutex.synchronize do
            keys = @by_base[base_key]
            return nil if keys.nil? || keys.empty?

            req_sig = request.accepted_encodings
            matched_key = nil
            stale = nil
            keys.each do |fkey|
              entry = @lru[fkey]
              if entry.nil? || now >= entry.expires_at
                (stale ||= []) << fkey
                next
              end
              if entry_matches?(entry, request, req_sig)
                matched_key = fkey
                break
              end
            end

            if stale
              stale.each { |fkey| remove_locked(fkey) }
            end
            return nil if matched_key.nil?

            entry = @lru.delete(matched_key)
            @lru[matched_key] = entry
            entry
          end
        end

        def invalidate(base_key)
          @mutex.synchronize do
            keys = @by_base[base_key]
            return if keys.nil? || keys.empty?

            keys.dup.each { |fkey| remove_locked(fkey) }
          end
        end

        def store(base_key, request, status, headers, body, etag, content_encoding, vary_names, max_age)
          return if max_age <= 0

          encoding_bit = FieldValue::AcceptEncoding::CODINGS.fetch(content_encoding || Compress::IDENTITY, 0)
          return if encoding_bit == 0

          vary_pairs = []
          vary_key = String.new(encoding: Encoding::BINARY)
          enc_sig = request.accepted_encodings
          vary_names.each do |name|
            if name == ACCEPT_ENCODING
              vary_key << "\0ae=#{enc_sig}"
              vary_pairs << [ACCEPT_ENCODING, nil]
            else
              raw = request[name]
              val = raw.nil? ? nil : raw.strip
              vary_key << "\0" << name << (val.nil? ? "\x01" : "=#{val}")
              vary_pairs << [name, val]
            end
          end
          if content_encoding && !vary_names.include?(ACCEPT_ENCODING)
            vary_key << "\0ce=" << content_encoding << ":" << enc_sig.to_s
          end
          full_key = "#{base_key}#{vary_key}"

          headers_bytes = 0
          headers.each { |n, v| headers_bytes += n.bytesize + v.bytesize }
          cost = ENTRY_OVERHEAD + ((headers.length + vary_pairs.length) * PAIR_OVERHEAD) + (full_key.bytesize * 2) + headers_bytes + body.bytesize
          return if cost > @max_entry_bytes || cost > @max_bytes

          expires = Process.clock_gettime(Process::CLOCK_MONOTONIC) + max_age
          entry = Entry.new(
            base_key,
            full_key,
            status,
            headers,
            body.dup.freeze,
            etag,
            encoding_bit,
            vary_pairs,
            enc_sig,
            expires,
            cost,
          )
          @mutex.synchronize do
            remove_locked(full_key) if @lru.key?(full_key)
            while @total_bytes + cost > @max_bytes && !@lru.empty?
              oldest_key, = @lru.first
              remove_locked(oldest_key)
            end
            return if @total_bytes + cost > @max_bytes

            variants = @by_base[base_key]
            remove_locked(variants.first) if variants && variants.length >= MAX_VARIANTS
            @lru[full_key] = entry
            (@by_base[base_key] ||= []) << full_key
            @total_bytes += cost
          end
        end

        private

        def entry_matches?(entry, request, req_sig)
          return false if (req_sig & entry.encoding_bit) == 0

          entry.vary_pairs.each do |name, expected|
            if name == ACCEPT_ENCODING
              return false unless entry.enc_signature == req_sig
            else
              raw = request[name]
              actual = raw.nil? ? nil : raw.strip
              return false unless actual == expected
            end
          end
          true
        end

        def remove_locked(full_key)
          entry = @lru.delete(full_key)
          return if entry.nil?

          @total_bytes -= entry.cost
          bucket = @by_base[entry.base_key]
          if bucket
            bucket.delete(full_key)
            @by_base.delete(entry.base_key) if bucket.empty?
          end
        end
      end

      # Intercepts X-Sendfile headers (before first write, deliver, or finish)
      # and captures cacheable GET responses.
      class InterceptResponse
        include Tana::Server::ResponseProxy

        def initialize(response, request, precompressed:, x_sendfile:, x_sendfile_root:, cache:, base_key:, cache_writable:)
          @response = response
          @request = request
          @precompressed = precompressed
          @x_sendfile = x_sendfile
          @x_sendfile_root = x_sendfile_root
          @cache = cache
          @base_key = base_key
          @cache_writable = cache_writable
          @handled = false
        end

        def write(bytes)
          return if @handled
          return if try_x_sendfile

          @response.write(bytes)
        end

        def deliver(body)
          return if @handled
          return if try_x_sendfile

          maybe_cache(body)
          @response.deliver(body)
        end

        def finish
          return if @handled
          return if try_x_sendfile

          @response.finish
        end

        private

        def try_x_sendfile
          return false unless @x_sendfile && !@response.head_sent?

          path = @response[X_SENDFILE]
          return false if path.nil? || path.empty?

          @response.fields.delete(X_SENDFILE)
          @response.fields.delete(CONTENT_LENGTH)
          real = resolve_sendfile_path(path)
          if real.nil?
            @handled = true
            FILE_HEADERS.each { |name| @response.fields.delete(name) }
            @response.status = @x_sendfile_root ? 403 : 404
            @response.finish
            return true
          end

          mime = @response[CONTENT_TYPE] || Static.mime_for(real)
          @handled = true
          @response.send_file(real, request: @request, content_type: mime, precompressed: @precompressed)
          true
        end

        def resolve_sendfile_path(path)
          return nil if path.include?("\0")
          return nil unless File.file?(path)

          real = File.realpath(path)
          if @x_sendfile_root
            prefix = @x_sendfile_root.end_with?("/") ? @x_sendfile_root : "#{@x_sendfile_root}/"
            return nil unless real.start_with?(prefix)
          end
          real
        rescue SystemCallError
          nil
        end

        def maybe_cache(body)
          return unless @cache && @cache_writable && @base_key
          return unless @response.status == 200
          return unless @response[SET_COOKIE].nil?

          max_age = Static.public_max_age(@response[CACHE_CONTROL])
          return if max_age.nil? || max_age <= 0

          vary_names = Static.parse_vary(@response[VARY])
          return if vary_names.nil?

          headers = []
          @response.fields.each do |name, value|
            next if name == CONTENT_LENGTH

            headers << [name, value]
          end
          ce = @response[CONTENT_ENCODING]
          ce = ce.strip.downcase if ce && !ce.empty?
          @cache.store(@base_key, @request, @response.status, headers, body, @response[ETAG], ce, vary_names, max_age)
        end
      end

      def self.mime_for(path)
        ext = File.extname(path).downcase
        MIME_TYPES[ext] || DEFAULT_MIME
      end

      # Parses Cache-Control for shared in-memory caching. Requires
      # public + immutable and a positive s-maxage or max-age so mutable
      # responses cannot become stale across multi-process workers.
      def self.public_max_age(cache_control)
        return nil if cache_control.nil? || cache_control.empty?

        is_public = false
        is_immutable = false
        max_age = nil
        s_maxage = nil
        cache_control.split(",").each do |part|
          token = part.strip.downcase
          return nil if token == "private" || token == "no-store" || token == "no-cache"

          if token == "public"
            is_public = true
          elsif token == "immutable"
            is_immutable = true
          elsif token.start_with?("s-maxage=")
            val = parse_nonneg_int(token.byteslice(9, token.bytesize - 9))
            return nil if val.nil?

            s_maxage = val
          elsif token.start_with?("max-age=")
            val = parse_nonneg_int(token.byteslice(8, token.bytesize - 8))
            return nil if val.nil?

            max_age = val
          end
        end
        return nil unless is_public && is_immutable

        ttl = s_maxage.nil? ? max_age : s_maxage
        ttl && ttl > 0 ? ttl : nil
      end

      def self.request_cache_directives(request)
        cc = request[CACHE_CONTROL]
        pragma = request[PRAGMA]
        no_cache = false
        no_store = false
        if cc && !cc.empty?
          return [true, true] if cc.bytesize > MAX_CACHE_CONTROL

          cc.split(",").each do |part|
            token = part.strip.downcase
            no_cache = true if token == "no-cache" || token == "max-age=0"
            no_store = true if token == "no-store"
          end
        end
        if !no_cache && pragma && pragma.downcase.include?("no-cache")
          no_cache = true
        end
        [no_cache, no_store]
      end

      # Parses Vary response header into sorted unique lowercased field
      # names, or nil if Vary contains "*" (uncacheable).
      def self.parse_vary(vary)
        return [] if vary.nil? || vary.empty?

        names = []
        vary.split(",").each do |part|
          token = part.strip.downcase
          next if token.empty?
          return nil if token == "*"

          names << token unless names.include?(token)
        end
        names.sort!
        names
      end

      def self.parse_nonneg_int(text)
        return nil if text.nil? || text.empty?

        i = 0
        while i < text.bytesize
          b = text.getbyte(i)
          return nil if b < 0x30 || b > 0x39

          i += 1
        end
        text.to_i
      end

      def initialize(app, root: nil, public_prefix: nil, precompressed: true, x_sendfile: false, x_sendfile_root: nil, cache_bytes: 0)
        @app = app
        if public_prefix
          raise ArgumentError, "public_prefix requires public_dir" unless root
          unless public_prefix.start_with?("/") && public_prefix.end_with?("/")
            raise ArgumentError, "public_prefix must start and end with /"
          end
        end
        @public_prefix = public_prefix
        if root && !Dir.exist?(root)
          raise ArgumentError, "public_dir does not exist: #{root.inspect}"
        end
        if x_sendfile_root && !Dir.exist?(x_sendfile_root)
          raise ArgumentError, "x_sendfile_root does not exist: #{x_sendfile_root.inspect}"
        end
        @real_root = root ? File.realpath(root) : nil
        @real_root_prefix = @real_root ? (@real_root.end_with?("/") ? @real_root : "#{@real_root}/") : nil
        @precompressed = precompressed
        @x_sendfile = x_sendfile
        @x_sendfile_root = x_sendfile_root ? File.realpath(x_sendfile_root) : nil
        @cache = cache_bytes > 0 ? AssetCache.new(cache_bytes) : nil
      end

      def call(request, response)
        if request.websocket?
          @app.call(request, response)
          return
        end

        method = request.request_method
        read_only = method == GET || method == HEAD

        if read_only && @real_root
          file_path = resolve_public_file(request.path)
          if file_path
            begin
              response.send_file(file_path, request: request, content_type: Static.mime_for(file_path), precompressed: @precompressed)
              return
            rescue Errno::ENOENT
              raise if response.head_sent?
            end
          end
        end

        base_key = nil
        no_cache = false
        no_store = false
        if @cache && read_only && request[AUTHORIZATION].nil? && request[RANGE].nil?
          no_cache, no_store = Static.request_cache_directives(request)
          base_key = build_base_key(request)
          unless no_cache || no_store
            entry = @cache.fetch(base_key, request)
            if entry
              serve_cached(request, response, entry)
              return
            end
          end
        end

        cache_writable = !base_key.nil? && method == GET && !no_store
        if @x_sendfile || cache_writable
          proxy = InterceptResponse.new(
            response,
            request,
            precompressed: @precompressed,
            x_sendfile: @x_sendfile,
            x_sendfile_root: @x_sendfile_root,
            cache: @cache,
            base_key: base_key,
            cache_writable: cache_writable,
          )
          @app.call(request, proxy)
          proxy.finish unless response.finished?
        else
          @app.call(request, response)
        end

        if @cache && !read_only && method != OPTIONS && response.status >= 200 && response.status < 400
          @cache.invalidate(build_base_key(request))
        end
      end

      private

      def resolve_public_file(raw_path)
        return nil if raw_path.nil? || raw_path.empty? || !raw_path.start_with?("/")

        decoded = raw_path
        if raw_path.include?("%".freeze) || !raw_path.ascii_only?
          decoded = Percent.decode(raw_path, 0, raw_path.bytesize, false)
        end
        return nil unless decoded.valid_encoding?
        return nil if @public_prefix && !decoded.start_with?(@public_prefix)
        return nil if decoded.include?("\0") || decoded.include?("\\")

        return nil if hidden_path?(decoded)

        candidate = File.join(@real_root, decoded)
        return nil unless File.file?(candidate)

        real = File.realpath(candidate)
        return nil unless real.start_with?(@real_root_prefix)

        return nil if hidden_path?(real.byteslice(@real_root_prefix.bytesize..))

        real
      rescue Error, SystemCallError
        nil
      end

      def hidden_path?(path)
        return false unless path.start_with?(".".freeze) || path.include?("/.".freeze)

        path.split("/").any? { |part| part.start_with?(".") && part != ".well-known" }
      end

      def build_base_key(request)
        scheme = request.hop_scheme || request.scheme || "http"
        authority = (request.forwarded_host || request.authority || "").downcase
        "#{scheme}|#{authority}|#{request.target}"
      end

      def serve_cached(request, response, entry)
        inm = request[IF_NONE_MATCH]
        if entry.etag && inm && etag_matches?(inm, entry.etag)
          response.status = 304
          entry.headers.each do |name, value|
            response.add(name, value) if NOT_MODIFIED_HEADERS.include?(name)
          end
          response[ETAG] = entry.etag if response[ETAG].nil?
          response.finish
          return
        end
        response.status = entry.status
        entry.headers.each { |name, value| response.add(name, value) }
        response.deliver(entry.body)
      end

      def etag_matches?(header, etag)
        return true if header.strip == "*"

        return false if header.bytesize > SendFile::MAX_ETAG_LIST

        target = strip_weak(etag)
        header.split(",").any? { |part| strip_weak(part.strip) == target }
      end

      def strip_weak(tag)
        tag.start_with?("W/") || tag.start_with?("w/") ? tag.byteslice(2, tag.bytesize - 2) : tag
      end
    end
  end
end
