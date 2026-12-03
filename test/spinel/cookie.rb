# Driver for the Spinel build of the cookie parser. The output under
# Spinel is compared with the output under CRuby (rake spinel).

require "tana/cookie"

def text(value)
  value.nil? ? "-" : value
end

def cookie(value)
  parsed = Tana::Cookie.parse(value)
  puts "cookie #{value.bytesize} bytes: #{parsed.count} pairs, #{parsed.skipped} skipped"
  i = 0
  while i < parsed.count && i < 8
    puts "  #{i}: [#{parsed.name(i)}] = [#{parsed.value(i)}] (#{parsed.value(i).bytesize} bytes)"
    i += 1
  end
end

cookie("")
cookie("SID=31d4d96e407aad42")
cookie("a=1; b=2; c=3")
cookie("a=1;b=2;\tc=3 ")
cookie(" a = 1 ;\tb\t=\t2\t")
cookie("a=b=c; t=abc==")
cookie("a=; b= ")
cookie("a=\"1\"; b=\"x y\"; c=%20+%3B; d=1,e=2")
cookie("$Version=1; a=1; $Path=/")
cookie("; a=1;; b=2; \t;")
cookie("a=1; nameless; b=2")
cookie("=1; b=2; =")
cookie("x=1; a=1\n; y=2")
cookie("a=1; big=" + ("x" * 4094) + "; b=2")
cookie("a=1; big=" + ("x" * 4093) + "; b=2")
cookie("a=1; b=\xff\xfe; d=\xC3\xA9; e=\xC0\xAF".b)

many = "c0=0"
i = 1
while i < 258
  many = many + "; c" + i.to_s + "=" + i.to_s
  i += 1
end
cookie(many)

parsed = Tana::Cookie.parse("a=1; b=2; a=3; ab=4; sid; sid=good")
puts "lookup: #{text(parsed["a"])} #{text(parsed["b"])} #{text(parsed["ab"])} #{text(parsed["sid"])} #{text(parsed["c"])} #{text(parsed[""])}"
