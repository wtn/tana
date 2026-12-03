require "llhttp"
require "tana/http1/chunked"
require "tana/http1/request"

# One HTTP/1.1 request through Tana and through llhttp, in one form:
# [:ok, method, target, minor version, fields, body, end offset],
# [:incomplete] or [:reject, reason].
module LLHttpDiff
  class Events < LLHttp::Delegate
    attr_reader :url, :fields, :body, :complete

    def initialize
      @url = "".b
      @fields = []
      @body = "".b
      @complete = false
      @value = true
    end

    def on_url(text)
      @url << text
    end

    def on_header_field(text)
      @fields << ["".b, "".b] if @value
      @value = false
      @fields.last[0] << text
    end

    def on_header_value(text)
      @value = true
      @fields.last[1] << text
    end

    def on_body(text)
      @body << text
    end

    def on_message_complete
      @complete = true
    end
  end

  def self.llhttp(wire)
    events = Events.new
    parser = LLHttp::Parser.new(events, type: :request)
    offset = 0
    while offset < wire.bytesize && !events.complete
      parser << wire.byteslice(offset, 1)
      offset += 1
    end
    return [:incomplete] unless events.complete

    fields = events.fields.map { |name, value| [name.downcase, value] }
    [:ok, parser.method_name, events.url, parser.http_minor, fields, events.body, offset]
  rescue LLHttp::Error => e
    [:reject, e.message]
  end

  PSEUDO = [":method", ":scheme", ":authority", ":path"].freeze

  # The request as the server frames it: the head parser, then the
  # chunked decoder or the content length.
  def self.tana(wire, max_head = 8192)
    size = Tana::HTTP1::Request.size(wire, max_head)
    return [:incomplete] if size == 0

    parser = Tana::HTTP1::Request.new
    parser.parse(wire, size, "http", max_head)
    block = parser.block
    method = target = authority = nil
    fields = []
    block.count.times do |i|
      name = block.name(i)
      value = block.value(i)
      case name
      when ":method" then method = value
      when ":path" then target = value
      when ":authority" then authority = value
      when ":scheme", ":protocol", "te" then nil
      else fields << [name, value]
      end
    end
    body = "".b
    finish = size
    if parser.chunked?
      decoder = Tana::HTTP1::Chunked.new(1_048_576)
      finish += decoder.feed(wire, size)
      body << decoder.take_data
      return [:incomplete] unless decoder.done?
    else
      return [:incomplete] if wire.bytesize - size < parser.content_length

      body << wire.byteslice(size, parser.content_length)
      finish += parser.content_length
    end
    method = "GET" if parser.websocket?
    [:ok, method, target, parser.version == "HTTP/1.0" ? 0 : 1, fields, body, finish, authority, parser.websocket?]
  rescue Tana::Error => e
    [:reject, e.rule]
  end
end
