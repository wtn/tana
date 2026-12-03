require "test_helper"
require "tana/http2/field_name"

class TestFieldName < Minitest::Test
  include TanaTest

  def test_constants_match_the_table
    assert_equal ":authority", Tana::HTTP2::FieldName.name_of(Tana::HTTP2::FieldName::AUTHORITY)
    assert_equal ":method", Tana::HTTP2::FieldName.name_of(Tana::HTTP2::FieldName::METHOD)
    assert_equal ":path", Tana::HTTP2::FieldName.name_of(Tana::HTTP2::FieldName::PATH)
    assert_equal ":scheme", Tana::HTTP2::FieldName.name_of(Tana::HTTP2::FieldName::SCHEME)
    assert_equal ":status", Tana::HTTP2::FieldName.name_of(Tana::HTTP2::FieldName::STATUS)
    assert_equal ":protocol", Tana::HTTP2::FieldName.name_of(Tana::HTTP2::FieldName::PROTOCOL)
    assert_equal "authorization", Tana::HTTP2::FieldName.name_of(Tana::HTTP2::FieldName::AUTHORIZATION)
    assert_equal "content-length", Tana::HTTP2::FieldName.name_of(Tana::HTTP2::FieldName::CONTENT_LENGTH)
    assert_equal "content-type", Tana::HTTP2::FieldName.name_of(Tana::HTTP2::FieldName::CONTENT_TYPE)
    assert_equal "cookie", Tana::HTTP2::FieldName.name_of(Tana::HTTP2::FieldName::COOKIE)
    assert_equal "host", Tana::HTTP2::FieldName.name_of(Tana::HTTP2::FieldName::HOST)
    assert_equal "set-cookie", Tana::HTTP2::FieldName.name_of(Tana::HTTP2::FieldName::SET_COOKIE)
  end

  def test_names_are_unique_frozen_and_lowercase
    names = Tana::HTTP2::FieldName::NAMES.drop(1)

    assert_equal names.length, names.uniq.length
    assert names.all?(&:frozen?)
    assert names.all? { |name| name.match?(/\A:?[a-z0-9-]+\z/) }
  end

  def test_id_of_a_string
    assert_equal Tana::HTTP2::FieldName::COOKIE, Tana::HTTP2::FieldName.id("cookie")
    assert_equal 0, Tana::HTTP2::FieldName.id("x-unlisted")
    assert_equal 0, Tana::HTTP2::FieldName.id("Cookie")
    assert_equal 0, Tana::HTTP2::FieldName.id("")
  end

  def test_lookup_in_a_buffer
    buffer = binary("..cookie..content-length")

    assert_equal Tana::HTTP2::FieldName::COOKIE, Tana::HTTP2::FieldName.lookup(buffer, 2, 6)
    assert_equal Tana::HTTP2::FieldName::CONTENT_LENGTH, Tana::HTTP2::FieldName.lookup(buffer, 10, 14)
    assert_equal 0, Tana::HTTP2::FieldName.lookup(buffer, 1, 6)
    assert_equal 0, Tana::HTTP2::FieldName.lookup(buffer, 2, 5)
    assert_equal 0, Tana::HTTP2::FieldName.lookup(buffer, 0, 0)
    assert_equal 0, Tana::HTTP2::FieldName.lookup(binary("x" * 200), 0, 200)
  end

  def test_rails_response_fields_have_ids
    %w[referrer-policy x-permitted-cross-domain-policies x-runtime x-xss-protection].each do |field|
      assert_operator Tana::HTTP2::FieldName.id(field), :>, Tana::HTTP2::FieldName::PROTOCOL
    end
  end

  def test_lookup_finds_each_name
    Tana::HTTP2::FieldName::NAMES.each_with_index do |name, id|
      next if id == 0

      assert_equal id, Tana::HTTP2::FieldName.lookup(binary("#{name}!"), 0, name.bytesize), name
      assert_equal id, Tana::HTTP2::FieldName.lookup_ci(binary("!#{name.upcase}!"), 1, name.bytesize), name
      assert_equal id, Tana::HTTP2::FieldName.id(name)
    end
  end

  def test_lookup_ci_checks_the_whole_field
    %w[hast HxST X t].each do |field|
      assert_equal 0, Tana::HTTP2::FieldName.lookup_ci(binary(field), 0, field.bytesize)
    end
  end
end
