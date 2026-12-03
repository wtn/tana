require "digest/sha1"

module Tana
  module HTTP1
    GUID = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11".freeze

    #: (String) -> String
    def self.accept_value(key)
      [Digest::SHA1.digest(key + GUID)].pack("m0")
    end
  end
end
