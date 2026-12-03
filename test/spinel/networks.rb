# Driver for the Spinel build of the trusted proxy list
# (Tana::Server::Networks and Tana::Server::Proxy): prefixes, the
# match of an address by value, and a malformed entry.

require "tana/server/proxy"

list = Tana::Server::Networks.new(["10.20.0.0/16", "192.0.2.7", "2001:db8:aa00::/40", "0:0:0:0:0:0:0:1", "::ffff:198.51.100.0/120"])
puts "count #{list.count}"
["10.20.255.255", "10.21.0.0", "192.0.2.7", "192.0.2.8", "2001:db8:aaff::1", "2001:db8:ab00::1", "::1", "2001:DB8:AA00::9",
 "::ffff:10.20.3.4", "198.51.100.200", "198.51.101.1", "64:ff9b::192.0.2.1", "unknown", "", "10.0.0.256", "1::2::3", "fe80::1%lo0"].each do |text|
  puts "#{text.empty? ? "(empty)" : text} #{list.include?(text)}"
end

["10.0.0.0/33", "::1/129", "localhost", "10.0.0/8", "::ffff:10.0.0.0/8"].each do |entry|
  begin
    Tana::Server::Networks.new([entry])
    puts "#{entry} accepted"
  rescue Tana::Error => e
    puts "#{entry} #{e.rule}"
  end
end

block = Tana::HTTP2::HPACK::Block.new
block.add_strings("forwarded", "for=198.51.100.7, for=\"[2001:DB8::5]\", for=10.9.9.9")
fields = Tana::Fields.new(block)
proxy = Tana::Server::Proxy.new(Tana::Server::Proxy::FORWARDED, ["10.0.0.0/8", "2001:db8::/32"])
puts "trusted peer #{proxy.client_address("10.0.0.1", fields)}"
puts "other peer #{proxy.client_address("203.0.113.1", fields)}"
