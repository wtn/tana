# Driver for the Spinel build of the query parser. The output under
# Spinel is compared with the output under CRuby (rake spinel).

require "tana/query"

def text(value)
  value.nil? ? "-" : value
end

def query(input)
  begin
    parsed = Tana::Query.parse(input)
    puts "query #{input}: #{parsed.count} pairs"
    i = 0
    while i < parsed.count
      puts "  #{i}: [#{parsed.name(i)}] = [#{parsed.value(i)}] (#{parsed.value(i).bytesize} bytes)"
      i += 1
    end
  rescue Tana::Error => e
    puts "query #{input.bytesize} bytes: #{e.rule}: #{e.message}"
  end
end

def percent(input, plus)
  out = Tana::Percent.decode(input, 0, input.bytesize, plus)
  puts "percent #{input} plus #{plus}: [#{out}] #{out.bytesize} bytes valid #{out.valid_encoding?}"
end

percent("abc", false)
percent("%41%2b%2F%20", false)
percent("a+b%2B", true)
percent("a+b", false)
percent("100%", true)
percent("%4", true)
percent("%zz1", true)
percent("%%41", true)
percent("%C3%A9t%c3%a9", true)
percent("%C3", true)
puts "range: [#{Tana::Percent.decode("a=%41+b&c", 2, 5, true)}]"
puts "hex: #{Tana::Percent.hex(0x39)} #{Tana::Percent.hex(0x46)} #{Tana::Percent.hex(0x61)} #{Tana::Percent.hex(0x67)}"

query("")
query("a=1&b=2")
query("&&a=1&&")
query("flag&a=&=v&a=b=c")
query("q=a+b&c+d=1&p=%2B")
query("q=caf%c3%a9+au+lait&tags[]=a%26b&pct=100%25")
query("q=caf%C3%A9+au+lait&tags%5B%5D=a%26b&pct=100%25")
query("q=100%&r=%4&s=%zz1")
query("a=1;b=2")
query("q=%C3")
query("a=1&b=%C0%AF")
query("a=" + ("x" * 16_383))
query((["a=1"] * 513).join("&"))

def form(input, limit)
  begin
    parsed = limit < 0 ? Tana::Query.parse_form(input) : Tana::Query.parse_form(input, limit)
    puts "form #{input.bytesize} bytes: #{parsed.count} pairs"
  rescue Tana::Error => e
    puts "form #{input.bytesize} bytes: #{e.rule}: #{e.message}"
  end
end

form("a=" + ("x" * 20_000), -1)
form("a=" + ("x" * 20_000), 20_001)
form("a=%FF", -1)
form((["a=1"] * 4096).join("&"), -1)
form((["a=1"] * 4097).join("&"), -1)

parsed = Tana::Query.parse("a=1&b=2&a=3&c&tags%5B%5D=x")
puts "lookup: #{text(parsed["a"])} #{text(parsed["b"])} #{text(parsed["c"])} #{text(parsed["d"])} #{text(parsed["tags[]"])}"
puts "values: #{parsed.values("a").join(",")} (#{parsed.values("d").length})"

query("x=é%C3%A9")
