require "test_helper"
require "socket"
require "tana/rack"
require "tana/cli/command"
require "tana/request"
require "tana/server"
require "tana/server/http1"
require "tana/server/proxy"
require "tana/server/reactor"
require "tana/testing/transport"

# The two fields a listener can read the client from, kept apart: in
# forwarded mode the X-Forwarded-* fields are not read, and in
# x-forwarded-for mode the Forwarded field is not read.
class TestServerProxyModes < Minitest::Test
  include TanaTest

  Proxy = Tana::Server::Proxy
  PROXY = "10.0.0.1".freeze
  STRANGER = "198.51.100.7".freeze

  FORWARDED = ["forwarded", "for=203.0.113.9;proto=https;host=f.example"].freeze
  X_FOR = ["x-forwarded-for", "192.0.2.44"].freeze
  X_PROTO = ["x-forwarded-proto", "https"].freeze
  X_HOST = ["x-forwarded-host", "x.example"].freeze

  def fields(*pairs)
    block = Tana::HTTP2::HPACK::Block.new
    pairs.each { |name, value| block.add_strings(name, value) }
    Tana::Fields.new(block)
  end

  # The address, scheme and host that apply gives the request, with the
  # scheme of the hop as "http".
  def applied(proxy, peer, sent)
    request = Tana::Request.new(sent, Tana::Body.new(Tana::Testing::Transport.new, -1))
    proxy.apply(request, peer, sent, "http")
    [request.remote_address, request.hop_scheme, request.forwarded_host]
  end

  # The same three values from the single-purpose readers.
  def read(proxy, peer, sent)
    [proxy.client_address(peer, sent), proxy.forwarded_scheme(peer, sent, "http"), proxy.forwarded_host(peer, sent)]
  end

  def assert_proxy(expected, proxy, peer, sent)
    assert_equal expected, applied(proxy, peer, sent)
    assert_equal expected, read(proxy, peer, sent)
  end

  def test_forwarded_mode_reads_forwarded_alone
    proxy = Proxy.new(Proxy::FORWARDED, [PROXY], scheme: true, host: true)

    assert_proxy ["203.0.113.9", "https", "f.example"], proxy, PROXY, fields(FORWARDED, X_FOR, X_PROTO, X_HOST)
  end

  def test_forwarded_mode_does_not_read_the_x_forwarded_fields
    proxy = Proxy.new(Proxy::FORWARDED, [PROXY], scheme: true, host: true)

    assert_proxy [PROXY, "http", nil], proxy, PROXY, fields(X_FOR, X_PROTO, X_HOST)
  end

  def test_x_forwarded_for_mode_reads_the_x_forwarded_fields_alone
    proxy = Proxy.new(Proxy::X_FORWARDED_FOR, [PROXY], scheme: true, host: true)

    assert_proxy ["192.0.2.44", "https", "x.example"], proxy, PROXY, fields(FORWARDED, X_FOR, X_PROTO, X_HOST)
  end

  def test_x_forwarded_for_mode_does_not_read_forwarded
    proxy = Proxy.new(Proxy::X_FORWARDED_FOR, [PROXY], scheme: true, host: true)

    assert_proxy [PROXY, "http", nil], proxy, PROXY, fields(FORWARDED)
  end

  def test_a_peer_that_is_not_a_trusted_proxy_sets_nothing_in_either_mode
    sent = fields(FORWARDED, X_FOR, X_PROTO, X_HOST)

    [Proxy::FORWARDED, Proxy::X_FORWARDED_FOR].each do |mode|
      proxy = Proxy.new(mode, [PROXY])

      assert_proxy [STRANGER, "http", nil], proxy, STRANGER, sent
      assert_proxy [nil, "http", nil], proxy, nil, sent
    end
  end

  # The client wrote the first element and the proxy appended its own.
  def test_forwarded_mode_takes_scheme_and_host_from_the_element_of_the_proxy
    proxy = Proxy.new(Proxy::FORWARDED, [PROXY], scheme: true, host: true)
    sent = fields(["forwarded", "for=192.0.2.66;proto=https;host=forged.example, for=203.0.113.9;proto=http;host=real.example"])

    assert_proxy ["203.0.113.9", "http", "real.example"], proxy, PROXY, sent
  end

  # The element of the proxy has no proto and no host: the values of
  # the client's element are not used in their place.
  def test_forwarded_mode_does_not_fall_back_to_an_element_of_the_client
    proxy = Proxy.new(Proxy::FORWARDED, [PROXY], scheme: true, host: true)
    sent = fields(["forwarded", "for=192.0.2.66;proto=https;host=forged.example, for=203.0.113.9"])

    assert_proxy ["203.0.113.9", "http", nil], proxy, PROXY, sent
  end

  # The client wrote the first value of each list and the proxy
  # appended the second.
  def test_x_forwarded_for_mode_takes_the_last_value_of_each_list
    proxy = Proxy.new(Proxy::X_FORWARDED_FOR, [PROXY], scheme: true, host: true)
    sent = fields(
      ["x-forwarded-for", "192.0.2.66, 203.0.113.9"],
      ["x-forwarded-proto", "https, http"],
      ["x-forwarded-host", "forged.example, real.example"],
    )

    assert_proxy ["203.0.113.9", "http", "real.example"], proxy, PROXY, sent
  end

  # A field line the client sent ahead of the line of the proxy.
  def test_x_forwarded_for_mode_takes_the_last_field_line
    proxy = Proxy.new(Proxy::X_FORWARDED_FOR, [PROXY], scheme: true, host: true)
    sent = fields(
      ["x-forwarded-for", "192.0.2.66"],
      ["x-forwarded-proto", "https"],
      ["x-forwarded-host", "forged.example"],
      ["x-forwarded-for", "203.0.113.9"],
      ["x-forwarded-proto", "http"],
      ["x-forwarded-host", "real.example"],
    )

    assert_proxy ["203.0.113.9", "http", "real.example"], proxy, PROXY, sent
  end

  def test_trust_is_separate_for_each_field
    sent = fields(FORWARDED, X_FOR, X_PROTO, X_HOST)
    [Proxy::FORWARDED, Proxy::X_FORWARDED_FOR].each do |mode|
      address, host = mode == Proxy::FORWARDED ? ["203.0.113.9", "f.example"] : ["192.0.2.44", "x.example"]
      assert_proxy [address, "http", nil], Proxy.new(mode, [PROXY]), PROXY, sent
      assert_proxy [address, "https", nil], Proxy.new(mode, [PROXY], scheme: true), PROXY, sent
      assert_proxy [address, "http", host], Proxy.new(mode, [PROXY], host: true), PROXY, sent
    end
  end

  REQUEST = "GET / HTTP/1.1\r\n" \
            "Host: internal:9292\r\n" \
            "Forwarded: for=203.0.113.9;proto=https;host=f.example\r\n" \
            "X-Forwarded-For: 192.0.2.44\r\n" \
            "X-Forwarded-Proto: https\r\n" \
            "X-Forwarded-Host: x.example\r\n" \
            "Connection: close\r\n\r\n".freeze

  # The scheme, host and address the Rack app sees for REQUEST from
  # 127.0.0.1, on the threaded server and on the reactor.
  def served(proxy)
    rack_app = lambda do |env|
      raise "raw forwarding fields" if env.keys.grep(/\AHTTP_(X_)?FORWARDED/).any?
      [200, { "content-type" => "text/plain" }, ["#{env["rack.url_scheme"]}|#{env["HTTP_HOST"]}|#{env["REMOTE_ADDR"]}"]]
    end
    adapter = Tana::Rack::Adapter.new(rack_app)
    [false, true].map do |use_reactor|
      config = Tana::Server::Config.new
      config.proxy = proxy
      server = use_reactor ? Tana::Server::Reactor.new(adapter, config) : Tana::Server.new(adapter, config)
      Tana::Server::HTTP1.enable(server) unless use_reactor
      port = server.listen_tcp("127.0.0.1", 0)
      server.start
      begin
        socket = TCPSocket.new("127.0.0.1", port)
        socket.write(REQUEST)
        socket.read.split("\r\n\r\n", 2).last
      ensure
        socket&.close
        server.stop(1.0)
      end
    end
  end

  def test_a_server_in_forwarded_mode
    assert_equal ["https|f.example|203.0.113.9"] * 2, served(Proxy.new(Proxy::FORWARDED, ["127.0.0.1"], scheme: true, host: true))
  end

  def test_a_server_in_x_forwarded_for_mode
    assert_equal ["https|x.example|192.0.2.44"] * 2, served(Proxy.new(Proxy::X_FORWARDED_FOR, ["127.0.0.1"], scheme: true, host: true))
  end

  def test_a_server_that_does_not_trust_the_peer
    [Proxy::FORWARDED, Proxy::X_FORWARDED_FOR].each do |mode|
      assert_equal ["http|internal:9292|127.0.0.1"] * 2, served(Proxy.new(mode, [PROXY]))
    end
  end

  def test_a_server_without_a_proxy_setting
    assert_equal ["http|internal:9292|127.0.0.1"] * 2, served(nil)
  end

  # The command has no default field: a proxy that sends one field and
  # passes the other on from the client would let the client choose.
  def test_the_command_requires_a_field_with_a_trusted_proxy
    errors = capture_stderr { assert_equal :invalid, Tana::CLI::Command.proxy({ "--trust-proxy" => "10.0.0.1" }) }

    assert_equal "tana: --trust-proxy requires --proxy-header forwarded or --proxy-header x-forwarded-for\n", errors
    options = Tana::CLI::Command.parse(["--trust-proxy", PROXY, "--proxy-header", "forwarded", "--proxy-scheme", "--proxy-host"])
    assert_proxy ["203.0.113.9", "https", "f.example"], Tana::CLI::Command.proxy(options), PROXY, fields(FORWARDED, X_FOR)
    assert_proxy ["192.0.2.44", "http", nil], Tana::CLI::Command.proxy({ "--trust-proxy" => PROXY, "--proxy-header" => "X-Forwarded-For" }), PROXY, fields(FORWARDED, X_FOR)
  end

  def capture_stderr
    original = $stderr
    $stderr = StringIO.new
    yield
    $stderr.string
  ensure
    $stderr = original
  end
end
