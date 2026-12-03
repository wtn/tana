require "tana/error"

module Tana
  class Response
    # Adds one Set-Cookie field. The caller supplies a cookie-octet value.
    #: (String, String, ?path: String, ?domain: String?, ?max_age: Integer?, ?secure: bool, ?http_only: bool, ?same_site: Symbol, ?partitioned: bool) -> void
    def set_cookie(name, value, path: "/", domain: nil, max_age: nil, secure: false, http_only: false, same_site: :unset, partitioned: false)
      check_cookie_pair(name, value)
      check_cookie_scope(path, domain)
      if !max_age.nil? && (!max_age.is_a?(Integer) || max_age < 0)
        raise Error.new("SET-COOKIE-ATTRIBUTE", "max_age must be a non-negative integer")
      end

      lower = name.downcase
      host = lower.start_with?("__host-")
      if !secure && (host || lower.start_with?("__secure-") || same_site == :none || partitioned)
        raise Error.new("SET-COOKIE-SECURE", "this cookie requires Secure")
      end
      if host && (path != "/" || !domain.nil?)
        raise Error.new("SET-COOKIE-SECURE", "__Host- requires Path=/ and forbids Domain")
      end

      field = "#{name}=#{value}; Path=#{path}"
      field << "; Domain=" << domain if domain
      field << "; Max-Age=" << max_age.to_s unless max_age.nil?
      field << "; Secure" if secure
      field << "; HttpOnly" if http_only
      case same_site
      when :strict then field << "; SameSite=Strict"
      when :lax then field << "; SameSite=Lax"
      when :none then field << "; SameSite=None"
      when :unset then nil
      else
        raise Error.new("SET-COOKIE-ATTRIBUTE", "same_site must be :strict, :lax or :none")
      end
      field << "; Partitioned" if partitioned
      add("set-cookie", field)
    end

    #: (String, ?path: String, ?domain: String?, ?secure: bool, ?http_only: bool, ?same_site: Symbol, ?partitioned: bool) -> void
    def delete_cookie(name, path: "/", domain: nil, secure: false, http_only: false, same_site: :unset, partitioned: false)
      set_cookie(
        name, "", path: path, domain: domain, max_age: 0, secure: secure,
        http_only: http_only, same_site: same_site, partitioned: partitioned,
      )
    end

    private

    #: (String, String) -> void
    def check_cookie_pair(name, value)
      raise Error.new("SET-COOKIE-NAME", "empty cookie name") if name.empty?

      name.each_byte do |byte|
        next if cookie_alnum?(byte) || (byte >= 0x23 && byte <= 0x27)
        next if byte == 0x21 || byte == 0x2a || byte == 0x2b || byte == 0x2d || byte == 0x2e
        next if byte == 0x5e || byte == 0x5f || byte == 0x60 || byte == 0x7c || byte == 0x7e

        raise Error.new("SET-COOKIE-NAME", "invalid byte in cookie name")
      end
      value.each_byte do |byte|
        if byte < 0x21 || byte > 0x7e || byte == 0x22 || byte == 0x2c || byte == 0x3b || byte == 0x5c
          raise Error.new("SET-COOKIE-VALUE", "invalid byte in cookie value")
        end
      end
      nil
    end

    #: (String, String?) -> void
    def check_cookie_scope(path, domain)
      raise Error.new("SET-COOKIE-ATTRIBUTE", "cookie path must start with /") unless path.start_with?("/") && !path.end_with?(" ")

      path.each_byte do |byte|
        if byte < 0x20 || byte > 0x7e || byte == 0x3b
          raise Error.new("SET-COOKIE-ATTRIBUTE", "invalid byte in cookie path")
        end
      end
      return if domain.nil?

      host = domain.b.delete_prefix(".")
      if host.empty? || host.end_with?(".") || host.bytesize > 253
        raise Error.new("SET-COOKIE-ATTRIBUTE", "invalid cookie domain")
      end
      host.split(".").each do |label|
        if label.empty? || label.bytesize > 63 || label.start_with?("-") || label.end_with?("-")
          raise Error.new("SET-COOKIE-ATTRIBUTE", "invalid cookie domain label")
        end
        label.each_byte do |byte|
          unless cookie_alnum?(byte) || byte == 0x2d
            raise Error.new("SET-COOKIE-ATTRIBUTE", "invalid byte in cookie domain")
          end
        end
      end
      nil
    end

    #: (Integer) -> bool
    def cookie_alnum?(byte)
      (byte >= 0x30 && byte <= 0x39) || (byte >= 0x41 && byte <= 0x5a) || (byte >= 0x61 && byte <= 0x7a)
    end
  end
end
