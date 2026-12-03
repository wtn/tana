require "test_helper"
require "socket"
require "stringio"
require "tmpdir"
require "tana/client"
require "tana/server"
require "tana/server/access_log"
require "tana/server/control"

# One server with a UNIX socket listener and a TCP listener: the socket
# options of each, and the proxy trust by listener type.
class TestServerListeners < Minitest::Test
  include TanaTest

  class App
    def call(request, response)
      response.deliver("address=#{request.remote_address.inspect}")
    end
  end

  FORWARDED = [["forwarded", "for=203.0.113.9"]].freeze

  def start(proxy = nil)
    @dir = Dir.mktmpdir("tana-listeners")
    @path = File.join(@dir, "tana.sock")
    config = Tana::Server::Config.new
    config.proxy = proxy
    config.send_buffer_size = 300_000
    @server = Tana::Server.new(App.new, config)
    @server.listen_unix(@path)
    @port = @server.listen_tcp("127.0.0.1", 0)
    @server.start
    @clients = []
  end

  def teardown
    @clients&.each(&:close)
    @server&.stop(1.0)
    FileUtils.remove_entry(@dir) if @dir
  end

  def unix
    one = Tana::Client.unix(@path)
    one.start
    @clients << one
    one
  end

  def tcp
    one = Tana::Client.tcp("127.0.0.1", @port)
    one.start
    @clients << one
    one
  end

  # The sockets of the open sessions, by the class of the socket.
  def accepted
    sockets = []
    @server.each_session { |session| sockets << session.instance_variable_get(:@io) }
    sockets.group_by(&:class)
  end

  def test_one_server_answers_on_both_listeners
    start

    assert_equal "address=nil", unix.request("GET", "/").body
    assert_equal "address=\"127.0.0.1\"", tcp.request("GET", "/").body
  end

  def test_socket_options
    start
    unix.request("GET", "/")
    tcp.request("GET", "/")
    listening = @server.instance_variable_get(:@listeners).map { |listener| listener.instance_variable_get(:@socket) }
    server = listening.find { |socket| socket.is_a?(TCPServer) }
    sockets = accepted

    assert server.getsockopt(Socket::SOL_SOCKET, Socket::SO_REUSEADDR).bool
    assert_operator sockets[TCPSocket][0].getsockopt(Socket::IPPROTO_TCP, Socket::TCP_NODELAY).int, :>, 0
    # The send buffer setting applies to both socket types. NetBSD
    # takes half of the size.
    probe = Socket.new(:INET, :STREAM)
    size = Tana::Server::Listener.send_buffer(probe, 300_000)
    probe.close
    assert_operator size, :>=, 75_000
    assert_operator sockets[TCPSocket][0].getsockopt(Socket::SOL_SOCKET, Socket::SO_SNDBUF).int, :>=, size
    assert_operator sockets[UNIXSocket][0].getsockopt(Socket::SOL_SOCKET, Socket::SO_SNDBUF).int, :>=, size
  end

  # With no proxy setting the forwarded field is not read: the address
  # is the TCP peer, and nil on the UNIX socket.
  def test_no_proxy_setting
    start

    assert_equal "address=nil", unix.request("GET", "/", FORWARDED).body
    assert_equal "address=\"127.0.0.1\"", tcp.request("GET", "/", FORWARDED).body
  end

  # A TCP peer outside the list of proxy addresses keeps its own
  # address, and the forwarded field it sent is not believed.
  def test_tcp_peer_outside_the_trusted_list
    start(Tana::Server::Proxy.new(Tana::Server::Proxy::FORWARDED, ["192.0.2.7"]))

    assert_equal "address=\"127.0.0.1\"", tcp.request("GET", "/", FORWARDED).body
    assert_equal "address=nil", unix.request("GET", "/", FORWARDED).body
  end

  def test_tcp_peer_in_the_trusted_list
    start(Tana::Server::Proxy.new(Tana::Server::Proxy::FORWARDED, ["127.0.0.1"]))

    assert_equal "address=\"203.0.113.9\"", tcp.request("GET", "/", FORWARDED).body
    assert_equal "address=nil", unix.request("GET", "/", FORWARDED).body
  end

  # unix: true trusts each peer of the UNIX socket listener and no TCP
  # peer.
  def test_unix_peers_trusted_and_tcp_peers_not
    start(Tana::Server::Proxy.new(Tana::Server::Proxy::FORWARDED, [], unix: true))

    assert_equal "address=\"203.0.113.9\"", unix.request("GET", "/", FORWARDED).body
    assert_equal "address=\"127.0.0.1\"", tcp.request("GET", "/", FORWARDED).body
  end

  # True when the machine has the IPv6 loopback address.
  def ipv6?
    TCPServer.new("::1", 0).close
    true
  rescue SystemCallError, SocketError
    false
  end

  # A server with listeners on the hosts, their ports in @ports, and
  # the access log lines in @log.
  def start_tcp(hosts, proxy = nil)
    skip "the machine has no IPv6 loopback address" unless ipv6?

    @log = StringIO.new
    config = Tana::Server::Config.new
    config.proxy = proxy
    config.access_log = Tana::Server::AccessLog.new(@log)
    @server = Tana::Server.new(App.new, config)
    @ports = hosts.map { |host| @server.listen_tcp(host, 0) }
    @server.start
    @clients = []
  end

  def connect(host, port)
    one = Tana::Client.tcp(host, port)
    one.start
    @clients << one
    one
  end

  # A listener on ::1: the client address is ::1 in Tana::Request and
  # in the access log, with no brackets.
  def test_ipv6_listener
    start_tcp(["::1"])

    assert_equal "address=\"::1\"", connect("::1", @ports[0]).request("GET", "/").body
    assert_raises(SystemCallError) { TCPSocket.new("127.0.0.1", @ports[0]) }
    @server.stop(1.0)
    @server.config.access_log.close

    assert_match(/ address=::1 GET \/ status=200 /, @log.string)
  end

  # A listener on :: has the IPV6_V6ONLY setting of the system. Where
  # the listener takes an IPv4 client, the peer is an IPv4-mapped
  # address, which Tana shows as the IPv4 address.
  def test_listener_on_the_unspecified_ipv6_address
    start_tcp(["::"])

    assert_equal "address=\"::1\"", connect("::1", @ports[0]).request("GET", "/").body
    begin
      body = connect("127.0.0.1", @ports[0]).request("GET", "/").body
    rescue SystemCallError
      body = "refused"
    end
    puts "\n  a listener on :: for an IPv4 client: #{body}" if ENV["TANA_TEST_VERBOSE"]

    assert_includes ["address=\"127.0.0.1\"", "refused"], body
  end

  # REMOTE_ADDR of the Rack adapter for an IPv6 peer, and for an IPv4
  # client of a listener on ::.
  def test_rack_remote_addr_over_ipv6
    skip "the machine has no IPv6 loopback address" unless ipv6?

    require "tana/rack"
    app = Tana::Rack::Adapter.new(->(env) { [200, { "content-type" => "text/plain" }, ["REMOTE_ADDR=#{env["REMOTE_ADDR"]} HTTP_HOST=#{env["HTTP_HOST"]} SERVER_NAME=#{env["SERVER_NAME"]}"]] })
    @server = Tana::Server.new(app, Tana::Server::Config.new)
    port = @server.listen_tcp("::", 0)
    @server.start
    @clients = []
    body = connect("::1", port).request("GET", "/", [[":authority", "[::1]:#{port}"]]).body

    assert_equal "REMOTE_ADDR=::1 HTTP_HOST=[::1]:#{port} SERVER_NAME=[::1]", body
    begin
      body = connect("127.0.0.1", port).request("GET", "/").body
    rescue SystemCallError
      return
    end

    assert_equal "REMOTE_ADDR=127.0.0.1 HTTP_HOST=localhost SERVER_NAME=localhost", body
  end

  def test_peer_address_forms
    listener = Tana::Server::Listener

    assert_equal "192.0.2.1", listener.peer_address("::ffff:192.0.2.1")
    assert_equal "fe80::1", listener.peer_address("fe80::1%lo0")
    assert_equal "::1", listener.peer_address("::1")
    assert_equal "2001:db8::ffff:1", listener.peer_address("2001:db8::ffff:1")
    assert_equal "::ffff:c000:201", listener.peer_address("::ffff:c000:201")
    assert_equal "127.0.0.1", listener.peer_address("127.0.0.1")
  end

  # The list of proxy addresses with an IPv6 address: a peer on ::1
  # in the list has its forwarded field believed, and a peer on ::1
  # outside the list has not. The match is on the text of the
  # address as the system writes it.
  def test_ipv6_proxy_addresses
    start_tcp(["::1"], Tana::Server::Proxy.new(Tana::Server::Proxy::FORWARDED, ["::1"]))

    assert_equal "address=\"203.0.113.9\"", connect("::1", @ports[0]).request("GET", "/", FORWARDED).body
    assert_equal "address=\"2001:db8::7\"", connect("::1", @ports[0]).request("GET", "/", [["forwarded", "for=\"[2001:db8::7]:4711\""]]).body
    @server.stop(1.0)
    @server = nil
    start_tcp(["::1"], Tana::Server::Proxy.new(Tana::Server::Proxy::FORWARDED, ["2001:db8::1", "127.0.0.1"]))

    assert_equal "address=\"::1\"", connect("::1", @ports[0]).request("GET", "/", FORWARDED).body
  end

  # An IPv4 proxy that reaches a listener on :: matches its IPv4
  # address in the list.
  def test_ipv4_mapped_proxy_matches_the_ipv4_address
    start_tcp(["::"], Tana::Server::Proxy.new(Tana::Server::Proxy::FORWARDED, ["127.0.0.1"]))
    begin
      one = connect("127.0.0.1", @ports[0])
    rescue SystemCallError
      skip "a listener on :: takes no IPv4 client on this system"
    end

    assert_equal "address=\"203.0.113.9\"", one.request("GET", "/", FORWARDED).body
  end

  def test_stop_removes_the_socket_file
    start
    @server.stop(1.0)

    refute File.exist?(@path)
    assert_raises(Errno::ECONNREFUSED) { TCPSocket.new("127.0.0.1", @port) }
  end

  # NetBSD refuses SO_SNDBUF above a share of kern.sbmax with ENOBUFS.
  class SmallBuffers
    attr_reader :sizes

    def initialize(limit)
      @limit = limit
      @sizes = []
    end

    def setsockopt(_level, _option, size)
      @sizes << size
      raise Errno::ENOBUFS if size > @limit
    end
  end

  def test_send_buffer_above_the_system_limit_is_halved
    io = SmallBuffers.new(100_000)
    assert_equal 65_536, Tana::Server::Listener.send_buffer(io, 262_144)
    assert_equal [262_144, 131_072, 65_536], io.sizes
  end

  def test_send_buffer_the_system_refuses_keeps_the_default
    io = SmallBuffers.new(0)
    assert_equal 0, Tana::Server::Listener.send_buffer(io, 16_384)
    assert_equal [16_384, 8_192], io.sizes
    assert_equal 0, Tana::Server::Listener.send_buffer(io, 0)
    assert_equal [16_384, 8_192], io.sizes
  end

  def test_unix_mode_applies_to_data_listener_while_control_stays_0600
    Dir.mktmpdir("tana-unix-mode") do |dir|
      data_path = File.join(dir, "data.sock")
      ctrl_path = File.join(dir, "ctrl.sock")

      @server = Tana::Server.new(App.new, Tana::Server::Config.new)
      @server.listen_unix(data_path, mode: 0o660)
      @server.start

      ctrl = Tana::Server::Control.new(ctrl_path, server: @server)
      ctrl.start
      begin
        assert_equal 0o660, File.stat(data_path).mode & 0o777, "data UNIX socket did not apply 0660 mode"
        assert_equal 0o600, File.stat(ctrl_path).mode & 0o777, "control UNIX socket must remain 0600"
      ensure
        ctrl.stop
      end
    end
  end
end
