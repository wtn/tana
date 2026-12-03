require "support/captures_helper"
require "support/mutation_helper"

# Header blocks from the captures with bytes changed, removed and
# inserted. The decoder returns or raises Tana::Error, and the fields in
# the block stay inside the bytes of the block.
class TestMutation < Minitest::Test
  include CapturesTest
  include MutationTest

  ROUNDS = 4000

  def blocks
    ["curl-plain", "haproxy-plain", "nginx-plain", "curl-resize"].flat_map do |name|
      File.readlines(File.join(CAPTURES, "#{name}.txt"), chomp: true).filter_map do |line|
        header, payload = line.split
        [payload].pack("H*") if !line.start_with?("#") && header[6, 2] == "01" && payload
      end
    end
  end

  def test_mutated_header_blocks
    random = Random.new(20_261_203)
    sources = blocks
    errors = Hash.new(0)
    decoder = Tana::HTTP2::HPACK::Decoder.new(max_header_list_size: 4096)
    ROUNDS.times do
      wire = mutate(random, sources[random.rand(sources.length)])
      block = Tana::HTTP2::HPACK::Block.new
      begin
        decoder.decode(wire, 0, wire.bytesize, block)
      rescue Tana::Error => e
        errors[e.rule] += 1
        decoder = Tana::HTTP2::HPACK::Decoder.new(max_header_list_size: 4096) unless e.rule == "HPACK-LIST-SIZE"
      end
      size = 0
      block.count.times do |i|
        size += block.name_length(i) + block.value_length(i) + 32
        assert_equal block.value_length(i), block.value(i).bytesize
        assert_equal block.name_length(i), block.name(i).bytesize
      end
      assert_equal size, block.size
      assert_operator block.size, :<=, 4096
      assert_operator decoder.table.size, :<=, decoder.table.capacity
    end

    assert_operator errors.length, :>=, 6, errors.inspect
  end
end
