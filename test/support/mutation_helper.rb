module MutationTest
  def mutate(random, wire)
    wire = wire.dup
    (1 + random.rand(3)).times do
      position = random.rand(wire.bytesize + 1)
      case random.rand(4)
      when 0 then wire.setbyte(position, random.rand(256)) if position < wire.bytesize
      when 1 then wire.bytesplice(position, random.rand(4), "")
      when 2 then wire.bytesplice(position, 0, random.bytes(1 + random.rand(3)))
      else wire.bytesplice(position, wire.bytesize - position, "")
      end
    end
    wire
  end
end
