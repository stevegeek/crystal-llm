# ported from lib/ruby_llm/downloaded_file.rb @ ruby_llm 2.2.3
module CrystalLLM
  # A DownloadedFile contains a provider file's bytes. Save it with `#save`
  # or read the bytes with `#to_blob`.
  #
  #     CrystalLLM.download(file.id, provider: :openai).save("report.pdf")
  #
  # Divergence from ruby_llm: there a DownloadedFile is a String. A Crystal
  # String cannot be subclassed, so this wraps one: `to_s` returns it, `==`
  # compares with a String, and any other String method is forwarded to it.
  # The String holds the bytes as downloaded, which need not be valid UTF-8;
  # `to_slice` gives them as `Bytes`.
  class DownloadedFile
    include Support::Inspectable
    include Files::Saving

    @content : String

    def initialize(content : String | Bytes)
      @content = content.is_a?(Bytes) ? String.new(content) : content
    end

    # Writes the file bytes to *path*, expanding it first. Returns *path*.
    #
    #     file.save("report.pdf")
    def save(path : String | Path) : String | Path
      super
    end

    # Returns the raw file bytes as a String.
    def to_blob : String
      @content
    end

    # Returns the file's content.
    def to_s : String
      @content
    end

    def to_s(io : IO) : Nil
      io << @content
    end

    # Returns whether *other* holds the same bytes.
    def ==(other : DownloadedFile) : Bool
      @content == other.to_s
    end

    def ==(other : String) : Bool
      @content == other
    end

    def hash(hasher)
      @content.hash(hasher)
    end

    forward_missing_to @content

    private def inspect_attributes
      {byte_size: @content.bytesize}
    end
  end
end
