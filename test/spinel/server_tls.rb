# Driver for the Spinel build of the TLS listener: verifies TLS 1.3
# with ALPN h2 negotiation, a client with no ALPN extension, and
# rejection of an unsupported ALPN offer. The certificate is self-signed
# for localhost and the client does not verify it.

require "openssl"
require "socket"
require "tana/http2/frame"
require "tana/http2/hpack/encoder"
require "tana/server"
require "tana/server/tls"

CERTIFICATE = <<~PEM
-----BEGIN CERTIFICATE-----
MIIBNjCB3aADAgECAgEBMAoGCCqGSM49BAMCMBQxEjAQBgNVBAMMCWxvY2FsaG9z
dDAgFw0yNjEyMDEwMDAwMDBaGA8yMTI2MTIwMTAwMDAwMFowFDESMBAGA1UEAwwJ
bG9jYWxob3N0MFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAEPN4jlINQQ9FWy06R
ZXOotvw9ayDXby8RSFCO7IvhOCx90Nh6S5SjjQrSIJHOtkcG4rWgOjHR2K8caO/2
LCmDD6MeMBwwGgYDVR0RBBMwEYIJbG9jYWxob3N0hwR/AAABMAoGCCqGSM49BAMC
A0gAMEUCIDBruXZgGgaDGtK90R5Enzf6At5OOOKd1qXoL6yGbDfrAiEAqRwZ6d32
i03vCU7/oTVoQNmI+klk+oiPXaA4ggVpYGc=
-----END CERTIFICATE-----
PEM
KEY = <<~PEM
-----BEGIN EC PRIVATE KEY-----
MHcCAQEEIFqEA64uDyPqoM2TOSG7+Bh7W1NAr+z8vyCKBdiiHzV8oAoGCCqGSM49
AwEHoUQDQgAEPN4jlINQQ9FWy06RZXOotvw9ayDXby8RSFCO7IvhOCx90Nh6S5Sj
jQrSIJHOtkcG4rWgOjHR2K8caO/2LCmDDw==
-----END EC PRIVATE KEY-----
PEM
SNI_CERTIFICATE = <<~PEM
-----BEGIN CERTIFICATE-----
MIIBVTCB/KADAgECAgECMAoGCCqGSM49BAMCMBsxGTAXBgNVBAMMEGFwaS5leGFt
cGxlLnRlc3QwIBcNMjYxMjAxMDAwMDAwWhgPMjEyNjEyMDEwMDAwMDBaMBsxGTAX
BgNVBAMMEGFwaS5leGFtcGxlLnRlc3QwWTATBgcqhkjOPQIBBggqhkjOPQMBBwNC
AAR+HFlWIFR7VjwGEYMOtDk6YyNJ7eYmr28t4CXjPbhV8lX+cGx2jvyR6KgM4Mbk
255KyHtX7xPn3aHA3Vs/ftXooy8wLTArBgNVHREEJDAighBhcGkuZXhhbXBsZS50
ZXN0gg4qLmV4YW1wbGUudGVzdDAKBggqhkjOPQQDAgNIADBFAiEAkMwcqP4GcVF1
n5znv+cJnogol5VzOUWJBKomQY44xycCIHb+TBtyh91C1xMddLvHre/BAMxIyosh
YKzH21/vWRyO
-----END CERTIFICATE-----
PEM
SNI_KEY = <<~PEM
-----BEGIN EC PRIVATE KEY-----
MHcCAQEEIHX9TZR2dMSd0GVOqPjMQj30zfvEhsqUt83x+olAiQj3oAoGCCqGSM49
AwEHoUQDQgAEfhxZViBUe1Y8BhGDDrQ5OmMjSe3mJq9vLeAl4z24VfJV/nBsdo78
keioDODG5NueSsh7V+8T592hwN1bP37V6A==
-----END EC PRIVATE KEY-----
PEM

class Hello
  def call(request, response)
    response.deliver("hello " + request.path + " over " + request.hop_scheme)
  end
end

server = Tana::Server.new(Hello.new)
default_ctx = Tana::Server::TLS.context(CERTIFICATE, KEY)
sni_ctx = Tana::Server::TLS.context(SNI_CERTIFICATE, SNI_KEY)
Tana::Server::TLS.sni(default_ctx, { "api.example.test" => sni_ctx, "*.example.test" => sni_ctx })
port = Tana::Server::TLS.listen(server, "127.0.0.1", 0, default_ctx)
server.start
puts "listening #{port > 0}"

# 1. Client offering ALPN ["h2", "http/1.1"]: server selects "h2".
context = OpenSSL::SSL::SSLContext.new
context.verify_mode = OpenSSL::SSL::VERIFY_NONE
context.alpn_protocols = ["h2", "http/1.1"]
ssl = OpenSSL::SSL::SSLSocket.new(TCPSocket.new("127.0.0.1", port), context)
ssl.connect
puts "version #{ssl.ssl_version}"
puts "alpn #{ssl.alpn_protocol}"
out = String.new(encoding: Encoding::BINARY)
out << Tana::HTTP2::Frame::PREFACE
Tana::HTTP2::Frame.write_settings(out, 0)
block = String.new(encoding: Encoding::BINARY)
encoder = Tana::HTTP2::HPACK::Encoder.new
encoder.start(block)
encoder.field(block, ":method", "GET")
encoder.field(block, ":scheme", "https")
encoder.field(block, ":authority", "localhost")
encoder.field(block, ":path", "/a")
Tana::HTTP2::Frame.write_headers(out, 1, block, true, 16_384)
ssl.write(out)

buffer = String.new(encoding: Encoding::BINARY)
position = 0
body = String.new(encoding: Encoding::BINARY)
ended = false
until ended
  size = Tana::HTTP2::Frame.size(buffer, position, 16_384)
  if size == 0
    buffer.append_as_bytes(ssl.readpartial(16_384))
  else
    type = Tana::HTTP2::Frame.type(buffer, position)
    if Tana::HTTP2::Frame.stream_id(buffer, position) == 1
      if type == Tana::HTTP2::Frame::DATA
        body.append_as_bytes(buffer.byteslice(Tana::HTTP2::Frame.content_offset(buffer, position), Tana::HTTP2::Frame.content_length(buffer, position)))
      end
      ended = (Tana::HTTP2::Frame.flags(buffer, position) & Tana::HTTP2::Frame::FLAG_END_STREAM) != 0
      puts "frame #{type}"
    end
    position += size
  end
end
puts "body #{body}"
ssl.close

# 2. Client with no ALPN extension: still connects over TLS 1.3.
plain_ctx = OpenSSL::SSL::SSLContext.new
plain_ctx.verify_mode = OpenSSL::SSL::VERIFY_NONE
plain_ssl = OpenSSL::SSL::SSLSocket.new(TCPSocket.new("127.0.0.1", port), plain_ctx)
plain_ssl.connect
puts "no_alpn #{plain_ssl.alpn_protocol.nil?}"
plain_ssl.close

# 3. Client offering an unsupported ALPN protocol is rejected.
bad_ctx = OpenSSL::SSL::SSLContext.new
bad_ctx.verify_mode = OpenSSL::SSL::VERIFY_NONE
bad_ctx.alpn_protocols = ["spdy/3.1"]
bad_rejected = false
begin
  bad_ssl = OpenSSL::SSL::SSLSocket.new(TCPSocket.new("127.0.0.1", port), bad_ctx)
  bad_ssl.connect
  bad_ssl.read(1)
rescue OpenSSL::SSL::SSLError, IOError, SystemCallError
  bad_rejected = true
end
puts "bad_alpn_rejected #{bad_rejected}"

# 4. SNI exact match, wildcard match, and default fallback.
["api.example.test", "sub.example.test", "other.test"].each do |host|
  sni_client_ctx = OpenSSL::SSL::SSLContext.new
  sni_client_ctx.verify_mode = OpenSSL::SSL::VERIFY_NONE
  sni_client_ctx.alpn_protocols = ["h2"]
  sni_ssl = OpenSSL::SSL::SSLSocket.new(TCPSocket.new("127.0.0.1", port), sni_client_ctx)
  sni_ssl.hostname = host
  sni_ssl.connect
  puts "sni #{host} #{sni_ssl.peer_cert.subject} #{sni_ssl.alpn_protocol}"
  sni_ssl.close
end

server.stop(1.0)
puts "stopped"
