require_relative "support/stream_transport"

response = Tana::Response.new(StreamTransport.new, false)
stream = response.sse
stream.event("first\nsecond", event: "update", id: "42", retry_ms: 100)
stream.event("été".b, event: "café", id: "日")
stream.comment("heartbeat")
stream.close
