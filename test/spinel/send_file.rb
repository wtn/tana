require_relative "support/stream_transport"

transport = StreamTransport.new
block = Tana::HTTP2::HPACK::Block.new
block.add_known(Tana::HTTP2::FieldName::METHOD, "GET")
block.add_strings("range", "bytes=0-6")
request = Tana::Request.new(Tana::Fields.new(block), Tana::Body.new(transport, 0))
response = Tana::Response.new(transport, false)
response.send_file("README.md", request: request, chunk_size: 4)
puts response["content-range"]
puts response["etag"].to_s.start_with?("W/")
