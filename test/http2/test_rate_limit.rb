require "test_helper"
require "tana/http2/rate_limit"

class TestRateLimit < Minitest::Test
  def test_hit_is_true_above_the_limit_within_the_period
    limit = Tana::HTTP2::RateLimit.new(2, 10.0)

    refute limit.hit(100.0)
    refute limit.hit(101.0)
    assert limit.hit(102.0)
    assert limit.hit(109.9)
  end

  def test_the_count_starts_again_after_the_period
    limit = Tana::HTTP2::RateLimit.new(1, 10.0)

    refute limit.hit(100.0)
    assert limit.hit(105.0)
    refute limit.hit(110.0)
    assert limit.hit(111.0)
  end
end
