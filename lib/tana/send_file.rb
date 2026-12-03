require "tana/fields"
require "tana/error"
require "tana/field_value/range"

module Tana
  # Bounded-memory static file delivery over Tana::Response with
  # ETag / If-None-Match / If-Modified-Since (304), Range / If-Range
  # (206 / 416), and MIME type detection.
  module SendFile
    CHUNK_SIZE = 65_536
    DEFAULT_CONTENT_TYPE = "application/octet-stream".freeze
    BYTES = "bytes".freeze
    EMPTY = "".freeze
    GET = "GET".freeze
    HEAD = "HEAD".freeze
    INLINE = "inline".freeze

    HEADER_CONTENT_TYPE = "content-type".freeze
    HEADER_CONTENT_LENGTH = "content-length".freeze
    HEADER_CONTENT_RANGE = "content-range".freeze
    HEADER_CONTENT_DISPOSITION = "content-disposition".freeze
    HEADER_ACCEPT_RANGES = "accept-ranges".freeze
    HEADER_ETAG = "etag".freeze
    HEADER_LAST_MODIFIED = "last-modified".freeze
    HEADER_IF_MATCH = "if-match".freeze
    HEADER_IF_UNMODIFIED_SINCE = "if-unmodified-since".freeze
    HEADER_IF_NONE_MATCH = "if-none-match".freeze
    HEADER_IF_MODIFIED_SINCE = "if-modified-since".freeze
    HEADER_IF_RANGE = "if-range".freeze
    HEADER_RANGE = "range".freeze
    HEADER_ACCEPT_ENCODING = "accept-encoding".freeze
    HEADER_CONTENT_ENCODING = "content-encoding".freeze
    HEADER_VARY = "vary".freeze
    VARY_ACCEPT_ENCODING = "accept-encoding".freeze
    ZSTD_ENCODING = "zstd".freeze
    BR_ENCODING = "br".freeze
    GZIP_ENCODING = "gzip".freeze
    ZSTD_EXT = ".zst".freeze
    BR_EXT = ".br".freeze
    GZIP_EXT = ".gz".freeze

    MIME_TYPES = {
      ".avif" => "image/avif",
      ".css" => "text/css; charset=utf-8",
      ".csv" => "text/csv; charset=utf-8",
      ".gif" => "image/gif",
      ".gz" => "application/gzip",
      ".htm" => "text/html; charset=utf-8",
      ".html" => "text/html; charset=utf-8",
      ".ico" => "image/vnd.microsoft.icon",
      ".jpeg" => "image/jpeg",
      ".jpg" => "image/jpeg",
      ".js" => "text/javascript; charset=utf-8",
      ".json" => "application/json; charset=utf-8",
      ".map" => "application/json; charset=utf-8",
      ".mjs" => "text/javascript; charset=utf-8",
      ".mp3" => "audio/mpeg",
      ".mp4" => "video/mp4",
      ".pdf" => "application/pdf",
      ".png" => "image/png",
      ".svg" => "image/svg+xml",
      ".txt" => "text/plain; charset=utf-8",
      ".wasm" => "application/wasm",
      ".webm" => "video/webm",
      ".webp" => "image/webp",
      ".woff" => "font/woff",
      ".woff2" => "font/woff2",
      ".xml" => "application/xml; charset=utf-8",
      ".zip" => "application/zip",
    }.freeze

    MONTHS = {
      "Jan" => 1, "Feb" => 2, "Mar" => 3, "Apr" => 4,
      "May" => 5, "Jun" => 6, "Jul" => 7, "Aug" => 8,
      "Sep" => 9, "Oct" => 10, "Nov" => 11, "Dec" => 12,
    }.freeze

    # Streams the file at path to response with conditional GET and byte
    # range support when request is provided. When precompressed is true,
    # serves a matching .zst, .br, or .gz sidecar file if accepted by the
    # client, setting Content-Encoding and Vary: accept-encoding.
    #: (Response, String, ?root: String?, ?request: Request?, ?content_type: String?, ?filename: String?, ?disposition: String?, ?chunk_size: Integer, ?precompressed: bool) -> void
    def self.deliver(response, path, root: nil, request: nil, content_type: nil, filename: nil, disposition: nil, chunk_size: CHUNK_SIZE, precompressed: false)
      raise Error.new("RESPONSE-HEAD-SENT", "send_file after the response head was sent") if response.head_sent?

      chunk_size = CHUNK_SIZE if chunk_size <= 0
      raise Error.new("SENDFILE-NOT-FILE", "send_file: invalid path") if path.include?("\0")

      path = within_root(root, path) if root
      original_path = path
      encoding = nil
      if precompressed && !request.nil?
        merge_vary(response, VARY_ACCEPT_ENCODING)
        encoding = choose_precompressed(path, request[HEADER_ACCEPT_ENCODING])
        unless encoding.nil?
          path = "#{path}#{encoding_extension(encoding)}"
        end
      end

      before = File.lstat(path)
      raise Error.new("SENDFILE-NOT-FILE", "send_file: expected a regular file") unless before.file?

      file = File.open(path, File::RDONLY | File::NOFOLLOW | File::NONBLOCK | File::BINARY)
      begin
        stat = file.stat
        parent = root ? File.dirname(path) : nil
        unless stat.file? && stat.dev == before.dev && stat.ino == before.ino && (parent.nil? || File.realpath(parent) == parent)
          raise Error.new("SENDFILE-NOT-FILE", "send_file: file changed while opening")
        end

        size = stat.size
        mtime = stat.mtime.utc
        mtime_sec = mtime.to_i
        last_modified = mtime.strftime("%a, %d %b %Y %H:%M:%S GMT")
        etag = response[HEADER_ETAG]
        if etag.nil?
          suffix = encoding.nil? ? EMPTY : "-#{encoding}"
          etag = "W/\"#{stat.dev.to_s(16)}-#{stat.ino.to_s(16)}-#{size.to_s(16)}-#{mtime_sec.to_s(16)}-#{mtime.nsec.to_s(16)}#{suffix}\""
          response[HEADER_ETAG] = etag
        end
        response[HEADER_LAST_MODIFIED] = last_modified if response[HEADER_LAST_MODIFIED].nil?
        response[HEADER_ACCEPT_RANGES] = BYTES if response[HEADER_ACCEPT_RANGES].nil?
        response[HEADER_CONTENT_ENCODING] = encoding unless encoding.nil?
        if content_type
          response[HEADER_CONTENT_TYPE] = content_type
        elsif response[HEADER_CONTENT_TYPE].nil?
          response[HEADER_CONTENT_TYPE] = mime_type(original_path)
        end
        if disposition || filename
          response[HEADER_CONTENT_DISPOSITION] = format_disposition(disposition || INLINE, filename)
        end

        read_method = !request.nil? && (request.request_method == GET || request.request_method == HEAD)
        if request && precondition_failed?(request, etag, mtime_sec)
          response.status = 412
          response.deliver(EMPTY)
          return
        end
        if request && not_modified?(request, etag, mtime_sec, read_method)
          response.status = read_method ? 304 : 412
          response.finish
          return
        end

        offset = 0
        length = size
        if request && request.request_method == GET
          range_header = request[HEADER_RANGE]
          if range_header && range_allowed?(request, etag)
            parser = FieldValue::Range.new
            parsed = false
            begin
              parsed = parser.parse(range_header) == FieldValue::Range::BYTES
            rescue Error
              parsed = false
            end
            if parsed
              unless parser.satisfiable?(size)
                response.status = 416
                response[HEADER_CONTENT_RANGE] = "bytes */#{size}"
                response.deliver(EMPTY)
                return
              end
              offset = parser.offset(size)
              length = parser.length(size)
              response.status = 206
              response[HEADER_CONTENT_RANGE] = "bytes #{offset}-#{offset + length - 1}/#{size}"
            end
          end
        end

        response[HEADER_CONTENT_LENGTH] = length.to_s
        if length == 0 || (!request.nil? && request.request_method == HEAD)
          response.finish
          return
        end

        return if response.send_file_body(file, offset, length)

        file.seek(offset) if offset > 0
        if length <= chunk_size
          data = file.read(length) || EMPTY
          response.deliver(data)
        else
          buf = String.new(encoding: Encoding::BINARY, capacity: chunk_size)
          remaining = length
          while remaining > 0
            want = remaining < chunk_size ? remaining : chunk_size
            chunk = file.read(want, buf)
            break if chunk.nil? || chunk.empty?

            response.write(chunk)
            remaining -= chunk.bytesize
          end
          response.finish
        end
      ensure
        file.close unless file.closed?
      end
    end

    #: (String) -> String
    def self.encoding_extension(encoding)
      return ZSTD_EXT if encoding == ZSTD_ENCODING
      return BR_EXT if encoding == BR_ENCODING

      GZIP_EXT
    end

    #: (Response, String) -> void
    def self.merge_vary(response, token)
      existing = response[HEADER_VARY]
      if existing.nil? || existing.empty?
        response[HEADER_VARY] = token
        return
      end
      parts = existing.split(",")
      i = 0
      while i < parts.length
        return if parts[i].strip.downcase == token || parts[i].strip == "*"

        i += 1
      end
      response[HEADER_VARY] = "#{existing}, #{token}"
    end

    #: (String, String?) -> String?
    def self.choose_precompressed(path, accept_encoding)
      return nil if accept_encoding.nil? || accept_encoding.empty?

      if accepts_encoding?(accept_encoding, ZSTD_ENCODING) && regular_sidecar?(path + ZSTD_EXT)
        return ZSTD_ENCODING
      end
      if accepts_encoding?(accept_encoding, BR_ENCODING) && regular_sidecar?(path + BR_EXT)
        return BR_ENCODING
      end
      if accepts_encoding?(accept_encoding, GZIP_ENCODING) && regular_sidecar?(path + GZIP_EXT)
        return GZIP_ENCODING
      end

      nil
    end

    #: (String) -> bool
    def self.regular_sidecar?(candidate)
      File.lstat(candidate).file?
    rescue SystemCallError
      false
    end

    # True when header accepts target encoding with q > 0.
    #: (String, String) -> bool
    def self.accepts_encoding?(header, target)
      wildcard = false
      parts = header.split(",")
      i = 0
      while i < parts.length
        entry = parts[i].strip
        i += 1
        next if entry.empty?

        semi = entry.index(";")
        name = (semi.nil? ? entry : entry.byteslice(0, semi)).strip.downcase
        q = 1.0
        unless semi.nil?
          params = entry.byteslice(semi + 1, entry.bytesize - semi - 1).split(";")
          j = 0
          while j < params.length
            param = params[j].strip
            j += 1
            eq = param.index("=")
            next if eq.nil?

            if param.byteslice(0, eq).strip.downcase == "q"
              q = param.byteslice(eq + 1, param.bytesize - eq - 1).strip.to_f
              break
            end
          end
        end
        return q > 0.0 if name == target

        wildcard = q > 0.0 if name == "*"
      end
      wildcard
    end

    #: (String, String) -> String
    def self.within_root(root, path)
      if path.empty? || path.include?("\0") || path.start_with?("/")
        raise Error.new("SENDFILE-NOT-FILE", "send_file: expected a relative path within root")
      end

      parts = path.split("/")
      clean = []
      i = 0
      while i < parts.length
        part = parts[i]
        if part == ".."
          raise Error.new("SENDFILE-NOT-FILE", "send_file: expected a relative path within root")
        elsif !part.empty? && part != "."
          clean << part
        end
        i += 1
      end
      raise Error.new("SENDFILE-NOT-FILE", "send_file: expected a relative path within root") if clean.empty?

      base = File.realpath(root)
      candidate = base == "/" ? "/#{clean.join("/")}" : "#{base}/#{clean.join("/")}"
      parent = File.dirname(candidate)
      unless File.realpath(parent) == parent
        raise Error.new("SENDFILE-NOT-FILE", "send_file: path escapes root or crosses a symlink")
      end

      candidate
    end

    #: (String) -> String
    def self.mime_type(path)
      ext = File.extname(path).downcase
      MIME_TYPES[ext] || DEFAULT_CONTENT_TYPE
    end

    #: (String, String?) -> String
    def self.format_disposition(disposition, filename)
      return disposition if filename.nil? || filename.empty?

      clean = String.new(encoding: Encoding::BINARY, capacity: filename.bytesize)
      encoded = String.new(encoding: Encoding::BINARY)
      non_ascii = false
      i = 0
      len = filename.bytesize
      while i < len
        byte = filename.getbyte(i)
        if byte == 0x22 || byte == 0x5c
          clean << 0x5c << byte
        elsif byte >= 0x80
          non_ascii = true
          clean << 0x5f unless (byte & 0xc0) == 0x80
        elsif byte >= 0x20 && byte != 0x7f
          clean << byte
        end
        if (byte >= 48 && byte <= 57) || (byte >= 65 && byte <= 90) || (byte >= 97 && byte <= 122) || byte == 45 || byte == 46 || byte == 95
          encoded << byte
        elsif byte >= 0x20 && byte != 0x7f
          encoded << "%" << byte.to_s(16).upcase
        end
        i += 1
      end
      value = "#{disposition}; filename=\"#{clean}\""
      non_ascii ? "#{value}; filename*=UTF-8''#{encoded}" : value
    end

    #: (Request, String, Integer) -> bool
    def self.precondition_failed?(request, etag, mtime_sec)
      match = request[HEADER_IF_MATCH]
      return !etag_match?(match, etag, true) if match

      since = request[HEADER_IF_UNMODIFIED_SINCE]
      return false unless since

      time = parse_http_date(since)
      time >= 0 && mtime_sec > time
    end

    # RFC 9110 13.1.2 & 13.1.3 conditional GET check.
    #: (Request, String, Integer, bool) -> bool
    def self.not_modified?(request, etag, mtime_sec, read_method)
      inm = request[HEADER_IF_NONE_MATCH]
      return etag_match?(inm, etag) unless inm.nil?
      return false unless read_method

      ims = request[HEADER_IF_MODIFIED_SINCE]
      return false if ims.nil?

      ims_sec = parse_http_date(ims)
      ims_sec >= 0 && mtime_sec <= ims_sec
    end

    # A file can change twice in one second, so Last-Modified is weak.
    #: (Request, String) -> bool
    def self.range_allowed?(request, etag)
      if_range = request[HEADER_IF_RANGE]
      return true if if_range.nil?

      etag.start_with?("\"") && Fields.trim_ows(if_range) == etag
    end

    #: (String, String, ?bool) -> bool
    def self.etag_match?(header, etag, strong = false)
      trimmed = Fields.trim_ows(header)
      return true if trimmed == "*"

      return false if strong && etag.start_with?("W/")

      target = strip_weak(etag)
      pos = 0
      len = header.bytesize
      while pos < len
        pos += 1 while pos < len && (header.getbyte(pos) == 0x20 || header.getbyte(pos) == 0x09 || header.getbyte(pos) == 0x2c)
        break if pos >= len

        start = pos
        if header.getbyte(pos) == 0x57 && pos + 1 < len && header.getbyte(pos + 1) == 0x2f
          pos += 2
        end
        if pos < len && header.getbyte(pos) == 0x22
          pos += 1
          pos += 1 while pos < len && header.getbyte(pos) != 0x22
          pos += 1 if pos < len
        else
          pos += 1 while pos < len && header.getbyte(pos) != 0x2c
        end
        token = Fields.trim_ows(header.byteslice(start, pos - start))
        return true if (strong ? token == etag : strip_weak(token) == target)
      end
      false
    end

    # Parses IMF-fixdate ("Sun, 06 Nov 1994 08:49:37 GMT") to UTC epoch
    # seconds, or -1 if invalid.
    #: (String) -> Integer
    def self.parse_http_date(value)
      trimmed = Fields.trim_ows(value)
      return -1 unless trimmed.bytesize == 29
      return -1 unless trimmed.getbyte(3) == 0x2c && trimmed.getbyte(4) == 0x20
      return -1 unless trimmed.getbyte(7) == 0x20 && trimmed.getbyte(11) == 0x20 && trimmed.getbyte(16) == 0x20
      return -1 unless trimmed.getbyte(19) == 0x3a && trimmed.getbyte(22) == 0x3a && trimmed.end_with?(" GMT")

      day = parse_digits(trimmed, 5, 2)
      month = MONTHS[trimmed.byteslice(8, 3)]
      year = parse_digits(trimmed, 12, 4)
      hour = parse_digits(trimmed, 17, 2)
      min = parse_digits(trimmed, 20, 2)
      sec = parse_digits(trimmed, 23, 2)
      return -1 if day < 1 || month.nil? || year < 1970 || hour < 0 || min < 0 || sec < 0

      time = Time.utc(year, month, day, hour, min, sec)
      return -1 unless time.strftime("%a, %d %b %Y %H:%M:%S GMT") == trimmed

      time.to_i
    rescue ArgumentError
      -1
    end

    #: (String) -> String
    def self.strip_weak(tag)
      tag.start_with?("W/") ? tag.byteslice(2, tag.bytesize - 2) : tag
    end

    #: (String, Integer, Integer) -> Integer
    def self.parse_digits(value, offset, count)
      result = 0
      i = 0
      while i < count
        byte = value.getbyte(offset + i)
        return -1 if byte < 0x30 || byte > 0x39

        result = (result * 10) + (byte - 0x30)
        i += 1
      end
      result
    end
  end
end
