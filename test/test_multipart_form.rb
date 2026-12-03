require "test_helper"
require "tana/multipart"
require "tana/multipart/form"

class TestMultipartForm < Minitest::Test
  include TanaTest

  # Records [name, filename, content_type, data] for each file part.
  class Files < Tana::Multipart::Sink
    attr_reader :parts, :ended

    def initialize
      @parts = []
      @ended = 0
    end

    def part(name, filename, content_type)
      @parts << [name, filename, content_type, "".b]
    end

    def data(bytes)
      @parts.last[3] << bytes
    end

    def part_end
      @ended += 1
    end
  end

  def field(name, value)
    "--b\r\nContent-Disposition: form-data; name=\"#{name}\"\r\n\r\n#{value}\r\n".b
  end

  def file(name, filename, data)
    "--b\r\nContent-Disposition: form-data; name=\"#{name}\"; filename=\"#{filename}\"\r\nContent-Type: image/png\r\n\r\n#{data}\r\n".b
  end

  def parse(form, text, chunk: 100_000)
    parser = Tana::Multipart.new("b", form)
    position = 0
    while position < text.bytesize
      parser.feed(text.byteslice(position, chunk))
      position += chunk
    end
    parser.finish
    form
  end

  def pairs(form)
    Array.new(form.count) { |i| [form.name(i), form.value(i)] }
  end

  def test_text_fields
    text = "#{field("title", "café au lait")}#{field("tags[]", "a")}#{field("tags[]", "b\r\nc")}#{field("empty", "")}--b--\r\n"
    [100_000, 1, 7].each do |chunk|
      form = parse(Tana::Multipart::Form.new, text, chunk: chunk)

      assert_equal [["title", "café au lait"], ["tags[]", "a"], ["tags[]", "b\r\nc"], ["empty", ""]], pairs(form)
      assert_equal "café au lait", form["title"]
      assert_equal "a", form["tags[]"]
      assert_equal ["a", "b\r\nc"], form.values("tags[]")
      assert_equal "", form["empty"]
      assert_nil form["missing"]
      assert_equal [], form.values("missing")
      assert_equal Encoding::UTF_8, form.value(0).encoding
    end
  end

  def test_no_parts
    form = parse(Tana::Multipart::Form.new, "--b--\r\n")

    assert_equal 0, form.count
    assert_raises(IndexError) { form.name(0) }
    assert_raises(IndexError) { form.value(-1) }
  end

  def test_file_parts_go_to_the_files_sink
    files = Files.new
    text = "#{field("a", "1")}#{file("upload", "x.png", "\x89PNG\xff")}#{field("b", "2")}#{file("other", "y", "")}--b--\r\n"
    form = parse(Tana::Multipart::Form.new(files), text, chunk: 3)

    assert_equal [["a", "1"], ["b", "2"]], pairs(form)
    assert_equal [["upload", "x.png", "image/png", "\x89PNG\xff".b], ["other", "y", "image/png", "".b]], files.parts
    assert_equal 2, files.ended
  end

  def test_file_part_without_a_files_sink
    assert_rule("MULTIPART-FILE") { parse(Tana::Multipart::Form.new, "#{file("upload", "x.png", "data")}--b--\r\n") }
    assert_rule("MULTIPART-FILE") { parse(Tana::Multipart::Form.new, "#{file("upload", "x.png", "")}--b--\r\n") }
  end

  # chrome-forms.txt: a file input with no file is a part with an empty
  # filename and no data.
  def test_unused_file_input_is_dropped
    text = "#{field("a", "1")}#{file("empty", "", "")}#{field("b", "2")}--b--\r\n"
    files = Files.new
    [100_000, 1].each do |chunk|
      assert_equal [["a", "1"], ["b", "2"]], pairs(parse(Tana::Multipart::Form.new, text, chunk: chunk))
      assert_equal [["a", "1"], ["b", "2"]], pairs(parse(Tana::Multipart::Form.new(files), text, chunk: chunk))
    end
    assert_equal [], files.parts
    assert_equal 0, files.ended
  end

  def test_empty_filename_with_data
    text = "#{file("upload", "", "data")}--b--\r\n"

    assert_rule("MULTIPART-FILE-NAME") { parse(Tana::Multipart::Form.new, text) }
    assert_rule("MULTIPART-FILE-NAME") { parse(Tana::Multipart::Form.new(Files.new), text, chunk: 1) }
  end

  def test_field_that_is_not_utf8
    assert_rule("MULTIPART-FIELD-UTF8") { parse(Tana::Multipart::Form.new, "#{field("a", "\xff")}--b--\r\n") }
    assert_rule("MULTIPART-FIELD-UTF8") { parse(Tana::Multipart::Form.new, "#{field("a", "\xC3")}--b--\r\n", chunk: 1) }
  end

  def test_field_length_limit
    fits = "#{field("a", "x" * 16)}--b--\r\n"
    over = "#{field("a", "x" * 17)}--b--\r\n"
    [100_000, 1].each do |chunk|
      assert_equal "x" * 16, parse(Tana::Multipart::Form.new(nil, 16), fits, chunk: chunk)["a"]
      assert_rule("MULTIPART-FIELD-LENGTH") { parse(Tana::Multipart::Form.new(nil, 16), over, chunk: chunk) }
    end
    assert_equal 262_144, Tana::Multipart::Form::MAX_FIELD_BYTES
  end

  # The names and the values of the text fields count; file data does
  # not.
  def test_total_length_limit
    files = Files.new
    text = "#{field("ab", "12345")}#{file("f", "x", "y" * 100)}#{field("cd", "678")}--b--\r\n"

    assert_equal 2, parse(Tana::Multipart::Form.new(files, 16, 12), text).count
    assert_rule("MULTIPART-FORM-LENGTH") { parse(Tana::Multipart::Form.new(Files.new, 16, 11), text) }
    assert_rule("MULTIPART-FORM-LENGTH") { parse(Tana::Multipart::Form.new(Files.new, 16, 11), text, chunk: 1) }
  end

  def test_parser_fails_after_a_form_error
    parser = Tana::Multipart.new("b", Tana::Multipart::Form.new)
    assert_rule("MULTIPART-FIELD-UTF8") { parser.feed("#{field("a", "\xff")}--b--\r\n") }
    assert_rule("MULTIPART-STATE") { parser.finish }
  end

  def test_loads_the_form_and_the_error
    loaded = IO.popen([RbConfig.ruby, "-I", File.expand_path("../lib", __dir__), "-e", <<~RUBY], &:read)
      before = $LOADED_FEATURES.dup
      require "tana/multipart/form"
      puts ($LOADED_FEATURES - before).map { |path| File.basename(path) }.sort
    RUBY

    assert_equal ["error.rb", "form.rb", "sink.rb"], loaded.split("\n")
  end
end
