# ported from lib/ruby_llm/stored_file.rb @ ruby_llm 2.3.0
module CrystalLLM
  # A file in a FileStore: its path, size, content type, and a digest of its
  # content. `FileStore#list` and `FileStore#find` return them, and
  # `Chat#after_file_write` callbacks receive each one the conversation
  # writes.
  #
  #     chat.file_store.list
  #     # => [#<CrystalLLM::StoredFile path: "report.pdf", byte_size: 2201344, content_type: "application/pdf">]
  #
  # Divergences from ruby_llm:
  # - `owner` is a String or a record of your application that includes
  #   `Accounting::Usage::Owner` (ruby_llm takes any object).
  # - `to_h` returns a NamedTuple, because `updated_at` is a Time and `owner`
  #   may be a record, neither of which a `Hash(String, JSON::Any)` can hold.
  #   It splats back into the constructor: `StoredFile.new(**file.to_h)`.
  class StoredFile
    include Support::Inspectable

    # Whoever wrote a file.
    alias Owner = Accounting::Usage::Owner | String

    # The path of the file inside its store, relative and with forward
    # slashes, such as "reports/q3.pdf".
    getter path : String

    # The size of the file in bytes.
    getter byte_size : Int64

    # The MIME type of the file, such as "application/pdf".
    getter content_type : String

    # A digest of the file's content that changes whenever the content does,
    # or nil when the store does not know one without reading the file. The
    # bundled stores use SHA-256 in hex.
    getter digest : String?

    # When the file was last written, or nil when the store does not say.
    getter updated_at : Time?

    # Who wrote the file, for stores that keep one, or nil. CrystalLLM stores
    # it and hands it back without interpreting it.
    getter owner : Owner?

    # :nodoc:
    def initialize(*, path : String, byte_size : Int, content_type : String, digest : String? = nil,
                   updated_at : Time? = nil, owner : Owner? = nil)
      @path = path
      @byte_size = byte_size.to_i64
      @content_type = content_type
      @digest = digest
      @updated_at = updated_at
      @owner = owner
    end

    # Returns the last part of `path`.
    #
    #     file.path     # => "reports/q3.pdf"
    #     file.filename # => "q3.pdf"
    def filename : String
      File.basename(path)
    end

    # Returns whether the content is text, like source code, CSV, or
    # Markdown, judged by its content type.
    def text? : Bool
      Files::MimeType.text?(content_type)
    end

    # Returns the file's size for people and models to read, such as
    # "2.1 MB".
    def human_size : String
      units = %w[bytes KB MB GB TB]
      size = byte_size.to_f64
      exponent = size.zero? ? 0 : Math.min((Math.log(size) / Math.log(1024)).floor.to_i, units.size - 1)
      return "#{byte_size} #{byte_size == 1 ? "byte" : "bytes"}" if exponent <= 0

      "#{(size / (1024_f64 ** exponent)).round(1)} #{units[exponent]}"
    end

    # Returns whether *other* is a StoredFile with the same path, size,
    # content type, and digest.
    def ==(other : StoredFile) : Bool
      path == other.path && byte_size == other.byte_size && content_type == other.content_type &&
        digest == other.digest
    end

    # :nodoc:
    def ==(other) : Bool
      false
    end

    # The same as `==`, as ruby_llm's `eql?` alias. Crystal's Hash and Set
    # compare keys with `==` and `#hash`.
    def eql?(other) : Bool
      self == other
    end

    # :nodoc:
    def hash(hasher)
      {path, byte_size, content_type, digest}.hash(hasher)
    end

    # Returns the attributes as a NamedTuple.
    def to_h
      {path: path, byte_size: byte_size, content_type: content_type, digest: digest, updated_at: updated_at,
       owner: owner}
    end

    private def inspect_attributes
      {path: path, byte_size: byte_size, content_type: content_type}
    end
  end
end
