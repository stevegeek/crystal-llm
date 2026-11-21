require "./spec_helper"
require "./support/file_store_contract"

# ported from spec/ruby_llm/file_store_spec.rb @ ruby_llm 2.2.3
# ruby_llm stubs methods and constants; here:
# - "leaves the five operations to subclasses" subclasses FileStore in the
#   spec file.
# - "deletes a folder file by file unless a subclass does better" runs the
#   base `delete_folder` on a store that counts its deletes.
# - "keeps a bounded number of conversions" lowers
#   `FileStore.cached_texts` where ruby_llm stubs CACHED_TEXTS.
# - "hands out copies of the content" has no counterpart: Crystal Strings
#   cannot be changed in place.

private class BareStore < CrystalLLM::FileStore
end

# A Memory store whose `delete_folder` is the base class's, deleting file by
# file.
private class FileByFileStore < CrystalLLM::FileStore::Memory
  getter deleted = [] of String

  def delete(path : String) : CrystalLLM::StoredFile?
    @deleted << path
    super
  end

  def delete_folder(path : String) : Array(CrystalLLM::StoredFile)
    path = CrystalLLM::FileStore.path(path)
    refuse_file(path) if self[path]

    list(path).compact_map { |file| delete(file.path) }
  end
end

private def subrip_config : CrystalLLM::Configuration
  config = CrystalLLM::Configuration.new
  config.file_converters["application/x-subrip"] = ->(attachment : CrystalLLM::Attachment) { "Converted: #{attachment.content}" }
  config
end

describe CrystalLLM::FileStore do
  describe ".path" do
    it "returns a relative path with forward slashes" do
      CrystalLLM::FileStore.path("./reports//q3.pdf").should eq("reports/q3.pdf")
      CrystalLLM::FileStore.path("/reports/q3.pdf").should eq("reports/q3.pdf")
      CrystalLLM::FileStore.path("reports\\q3.pdf").should eq("reports/q3.pdf")
    end

    it "refuses empty paths and dot parts" do
      ["", ".", "/", "a/../b", "..", "a\0b"].each do |name|
        expect_raises(ArgumentError, /not a path inside/) { CrystalLLM::FileStore.path(name) }
      end
    end
  end

  describe ".inside?" do
    it "treats a prefix as a folder" do
      CrystalLLM::FileStore.inside?("docs/a.md", "docs").should be_true
      CrystalLLM::FileStore.inside?("docs", "docs").should be_true
      CrystalLLM::FileStore.inside?("docsy.md", "docs").should be_false
      CrystalLLM::FileStore.inside?("anything", nil).should be_true
      CrystalLLM::FileStore.inside?("anything", "").should be_true
    end
  end

  describe ".filename" do
    it "keeps the base name, without leading dots a folder store would refuse" do
      CrystalLLM::FileStore.filename("uploads/.env").should eq("env")
      CrystalLLM::FileStore.filename("..notes.txt").should eq("notes.txt")
      CrystalLLM::FileStore.filename("..").should eq("file")
      CrystalLLM::FileStore.filename("report.pdf").should eq("report.pdf")
    end
  end

  it "leaves the five operations to subclasses" do
    store = BareStore.new

    expect_raises(NotImplementedError, /must implement list/) { store.list }
    expect_raises(NotImplementedError, /must implement \[\]/) { store["a.txt"] }
    expect_raises(NotImplementedError, /must implement read/) { store.read("a.txt") }
    expect_raises(NotImplementedError, /must implement delete/) { store.delete("a.txt") }
    expect_raises(NotImplementedError, /must implement write/) { store.write("a.txt", "x") }
  end

  it "detects the content type from the path, and from the content when the path says nothing" do
    png = FileStoreSpec.fixture("ruby.png")

    CrystalLLM::FileStore.content_type_for("notes.md", "").should eq("text/markdown")
    CrystalLLM::FileStore.content_type_for("logo", png).should eq("image/png")
    CrystalLLM::FileStore.content_type_for("blob", "").should eq("application/octet-stream")
  end

  it "detects the attachment type when the stored type is generic" do
    store = CrystalLLM::FileStore::Memory.new
    png = FileStoreSpec.fixture("ruby.png")

    ["application/octet-stream", "Application/Octet-Stream", "application/octet-stream; charset=binary"].each do |type|
      store.write("logo", png, content_type: type)

      store.attachment("logo").mime_type.should eq("image/png")
    end
  end

  it "deletes a folder file by file unless a subclass does better" do
    store = FileByFileStore.new
    store.write("reports/a.md", "a")

    store.delete_folder("reports").map(&.path).should eq(%w[reports/a.md])
    store.deleted.should eq(%w[reports/a.md])
  end

  it "keeps a bounded number of conversions in memory, forgetting the oldest" do
    CrystalLLM::FileStore.cached_texts = 2
    begin
      store = CrystalLLM::FileStore::Memory.new
      files = %w[a b c].map { |name| store.write("#{name}.txt", name) }

      files.first(2).each { |file| store.cache_text(file, "text of #{file.path}") }
      store.cached_text(files.first).should eq("text of a.txt")

      store.cache_text(files.last, "text of c.txt")
      files.map { |file| store.cached_text(file) }.should eq([nil, "text of b.txt", "text of c.txt"])
    ensure
      CrystalLLM::FileStore.cached_texts = CrystalLLM::FileStore::CACHED_TEXTS
    end
  end

  describe CrystalLLM::FileStore::Memory do
    it_behaves_like_a_file_store { CrystalLLM::FileStore::Memory.new }
    it_behaves_like_a_file_store_that_writes_under_its_lock { CrystalLLM::FileStore::Memory.new }

    it "keeps a stored type when converting a file that has no digest yet" do
      store = CrystalLLM::FileStore::Memory.new
      stored = store.write("captions", "Hello", content_type: "application/x-subrip")
      undigested = CrystalLLM::StoredFile.new(path: stored.path, byte_size: stored.byte_size,
        content_type: stored.content_type, updated_at: stored.updated_at)

      store.text_with_digest(undigested, config: subrip_config).should eq({"Converted: Hello", CrystalLLM::FileStore.digest("Hello")})
    end

    it "pairs a conversion with the bytes it read, not the digest it was handed" do
      store = CrystalLLM::FileStore::Memory.new
      old = store.write("captions", "Old", content_type: "application/x-subrip")
      store.write("captions", "New", content_type: "application/x-subrip")

      store.text_with_digest(old, config: subrip_config).should eq({"Converted: New", CrystalLLM::FileStore.digest("New")})
      store.cached_text(old).should be_nil
    end

    it "converts the same bytes again once they are stored with another type" do
      store = CrystalLLM::FileStore::Memory.new
      config = subrip_config
      store.write("captions", "Hello", content_type: "text/plain")
      store.text("captions", config: config).should eq("Hello")

      store.write("captions", "Hello", content_type: "application/x-subrip")
      store.text("captions", config: config).should eq("Converted: Hello")
    end

    it "uses an explicitly stored type when converting an extensionless file" do
      store = CrystalLLM::FileStore::Memory.new
      store.write("captions", "Hello", content_type: "application/x-subrip")

      store.attachment("captions").mime_type.should eq("application/x-subrip")
      store.text("captions", config: subrip_config).should eq("Converted: Hello")
    end

    it "records a SHA-256 digest and the time of each write" do
      store = CrystalLLM::FileStore::Memory.new
      file = store.write("a.txt", "hello")

      file.digest.should eq(Digest::SHA256.hexdigest("hello"))
      file.updated_at.should be_a(Time)
    end
  end
end
