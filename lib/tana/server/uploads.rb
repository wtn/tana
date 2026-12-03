require "tempfile"
require "tana/error"
require "tana/multipart/sink"

module Tana
  class Server
    # A sink for the file parts of a multipart/form-data body: each
    # part is written to a Tempfile. An app passes one to
    # Tana::Request#form, and the server closes it at the end of the
    # request, so an app that keeps a file moves or copies it before
    # it returns. The policy entries are in
    # docs/policy/multipart.md.
    class Uploads < Multipart::Sink
      MAX_FILES = 64
      MAX_FILE_BYTES = 104_857_600

      # The number of files.
      attr_reader :count #: Integer

      #: (?Integer, ?Integer) -> void
      def initialize(max_files = MAX_FILES, max_file_bytes = MAX_FILE_BYTES)
        @max_files = max_files
        @max_file_bytes = max_file_bytes
        @names = []
        @filenames = []
        @content_types = []
        @files = []
        @sizes = []
        @count = 0
        @size = 0
      end

      #: (String, String?, String?) -> void
      def part(name, filename, content_type)
        raise Error.new("MULTIPART-FILES", "multipart: more than #{@max_files} files") if @files.length == @max_files

        file = Tempfile.new("tana-upload")
        file.binmode
        @files << file
        @names << name
        @filenames << (filename || "")
        @content_types << (content_type || "")
        @size = 0
        nil
      end

      #: (String) -> void
      def data(bytes)
        @size += bytes.bytesize
        if @size > @max_file_bytes
          raise Error.new("MULTIPART-FILE-LENGTH", "multipart: the file of the part #{@names.last.inspect} is longer than #{@max_file_bytes} bytes")
        end

        @files.last.write(bytes)
        nil
      end

      #: () -> void
      def part_end
        @files.last.rewind
        @sizes << @size
        @count += 1
        nil
      end

      # The field name of the file at index, where 0 is the first.
      #: (Integer) -> String
      def name(index)
        check(index)
        @names[index]
      end

      # The file name as the client sent it, with directory separators.
      #: (Integer) -> String
      def filename(index)
        check(index)
        @filenames[index]
      end

      # The Content-Type of the part, or "".
      #: (Integer) -> String
      def content_type(index)
        check(index)
        @content_types[index]
      end

      # The Tempfile, at position 0.
      #: (Integer) -> Tempfile
      def file(index)
        check(index)
        @files[index]
      end

      #: (Integer) -> Integer
      def size(index)
        check(index)
        @sizes[index]
      end

      # The index of the first file with the field name, or -1.
      #: (String) -> Integer
      def index(name)
        index = 0
        while index < @count
          return index if @names[index] == name

          index += 1
        end
        -1
      end

      # Closes and removes the files, with the file of a part that did
      # not end. A second call changes nothing.
      #: () -> void
      def close
        @files.each(&:close!)
        @files.clear
        @count = 0
      end

      private

      #: (Integer) -> void
      def check(index)
        raise IndexError, "multipart: no file at index #{index}" if index < 0 || index >= @count
      end
    end
  end
end
