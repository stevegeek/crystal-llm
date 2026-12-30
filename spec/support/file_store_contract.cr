# ported from spec/support/file_store_contract.rb @ ruby_llm 2.3.0
#
# What every FileStore does, run against each store in the box: expand
# `it_behaves_like_a_file_store { build }` inside a `describe`, where the
# block builds a fresh store. ruby_llm's "binary encoding" check has no
# counterpart: a Crystal String holds the bytes as they are. "keeps the
# conversion when a caller changes the text it was given" is not ported: a
# String cannot be changed.
require "file_utils"

module FileStoreSpec
  FIXTURES = File.expand_path("../fixtures", __DIR__)

  def self.fixture(name : String) : String
    File.read(File.join(FIXTURES, name))
  end

  def self.fixture_path(name : String) : String
    File.join(FIXTURES, name)
  end

  # Yields a new empty folder, removed afterwards.
  def self.with_tempdir(prefix : String = "crystal_llm-files", & : String ->) : Nil
    root = File.join(Dir.tempdir, "#{prefix}-#{Random::Secure.hex(8)}")
    Dir.mkdir_p(root)
    begin
      yield root
    ensure
      FileUtils.rm_rf(root)
    end
  end

  # Runs the block in *count* fibers that start while the store's lock is
  # held, and returns what they return, in order.
  def self.contend_for_lock(store : CrystalLLM::FileStore, count : Int32,
                            &block : Int32 -> CrystalLLM::StoredFile) : Array(CrystalLLM::StoredFile)
    results = Channel({Int32, CrystalLLM::StoredFile | Exception}).new(count)
    started = 0
    store.with_lock do
      count.times do |index|
        spawn do
          started += 1
          results.send({index, block.call(index)})
        rescue error
          results.send({index, error})
        end
      end
      sleep 50.milliseconds
      started.should eq(count)
    end
    Array.new(count) { FileStoreSpec.receive(results) }.sort_by!(&.[0]).map do |(_, result)|
      result.is_a?(Exception) ? raise(result) : result
    end
  end

  def self.receive(channel : Channel(T)) : T forall T
    select
    when value = channel.receive
      value
    when timeout(10.seconds)
      raise "The store lock was never released"
    end
  end

  def self.attachment(content : String, filename : String) : CrystalLLM::Attachment
    CrystalLLM::Attachment.new(IO::Memory.new(content), filename: filename)
  end

  # An IO that only reads, as ruby_llm's object with nothing but `read`.
  class ReadOnly < IO
    def initialize(@io : IO)
    end

    def read(slice : Bytes) : Int32
      @io.read(slice)
    end

    def write(slice : Bytes) : Nil
      raise IO::Error.new("read only")
    end
  end

  # An IO that refuses a read of more than CHUNK bytes at once, so a store
  # must copy it in chunks. ruby_llm's version refuses a read of the whole
  # IO, which no Crystal IO is asked for.
  class ChunkedReader < IO
    CHUNK = 64 * 1024

    getter reads = 0

    def initialize(@io : IO)
    end

    def read(slice : Bytes) : Int32
      raise ArgumentError.new("read too much at once") if slice.size > CHUNK

      @reads += 1
      @io.read(slice)
    end

    def write(slice : Bytes) : Nil
      raise IO::Error.new("read only")
    end
  end
end

macro it_behaves_like_a_file_store(&build)
  it "writes, finds, reads, and deletes a file" do
    store = ({{ build.body }})
    file = store.write("notes/plan.md", "# Plan\n")

    {file.path, file.byte_size, file.content_type, file.filename}.should eq({"notes/plan.md", 7, "text/markdown", "plan.md"})
    store.find("notes/plan.md").path.should eq("notes/plan.md")
    store["notes/plan.md"].not_nil!.byte_size.should eq(7)
    store.read("notes/plan.md").should eq("# Plan\n")
    store.exist?("notes/plan.md").should be_true
    store.delete("notes/plan.md").not_nil!.path.should eq("notes/plan.md")
    store["notes/plan.md"].should be_nil
    store.exist?("notes/plan.md").should be_false
    store.delete("notes/plan.md").should be_nil
  end

  it "raises FileNotFoundError from find, and returns nil from [], for a missing file" do
    store = ({{ build.body }})

    expect_raises(CrystalLLM::FileNotFoundError, "No file at missing.md") { store.find("missing.md") }
    store["missing.md"].should be_nil
  end

  it "refuses to delete a folder with delete" do
    store = ({{ build.body }})
    store.write("reports/q3.md", "Q3")

    expect_raises(ArgumentError, /reports is a folder.*delete_folder/) { store.delete("reports") }
    store.exist?("reports/q3.md").should be_true
  end

  it "deletes a folder and returns its files with delete_folder" do
    store = ({{ build.body }})
    store.write("reports/q3.md", "Q3")
    store.write("reports/2026/q4.md", "Q4")
    store.write("reportsy.md", "beside the folder")

    store.delete_folder("reports").map(&.path).should eq(%w[reports/2026/q4.md reports/q3.md])
    store.list.map(&.path).should eq(%w[reportsy.md])
    store.delete_folder("reports").should eq([] of CrystalLLM::StoredFile)
  end

  it "refuses to write a file over a folder" do
    store = ({{ build.body }})
    store.write("reports/q3.md", "Q3")

    expect_raises(ArgumentError, "reports is a folder, not a file") { store.write("reports", "oops") }
    store.list.map(&.path).should eq(%w[reports/q3.md])
    store.read("reports/q3.md").should eq("Q3")
  end

  it "refuses to delete a file with delete_folder" do
    store = ({{ build.body }})
    store.write("notes.md", "hello")

    expect_raises(ArgumentError, /notes.md is a file.*delete/) { store.delete_folder("notes.md") }
    store.exist?("notes.md").should be_true
  end

  it "refuses to delete everything at once" do
    store = ({{ build.body }})

    expect_raises(ArgumentError, /not a path inside/) { store.delete_folder(".") }
  end

  it "remembers the digest of what the model read at a path" do
    store = ({{ build.body }})
    store.write("notes.md", "hello")
    store.read_digest("notes.md").should be_nil

    store.record_read("notes.md", "abc123")

    store.read_digest("notes.md").should eq("abc123")
    store.read_digest("./notes.md").should eq("abc123")
  end

  it "runs a block under its lock, reentrantly, and returns its value" do
    store = ({{ build.body }})

    store.with_lock { store.with_lock { 42 } }.should eq(42)
  end

  it "replaces a file written twice" do
    store = ({{ build.body }})
    store.write("a.txt", "one")
    store.write("a.txt", "three")

    store.read("a.txt").should eq("three")
    store.list.map(&.path).should eq(["a.txt"])
  end

  it "writes an IO and keeps a given content type" do
    store = ({{ build.body }})
    file = store.write("data", IO::Memory.new(%({"a":1})), content_type: "application/json")

    file.content_type.should eq("application/json")
    store.read("data").should eq(%({"a":1}))
  end

  it "keeps binary content byte for byte" do
    store = ({{ build.body }})
    png = FileStoreSpec.fixture("ruby.png")
    store.write("images/ruby.png", png)

    store.read("images/ruby.png").to_slice.should eq(png.to_slice)
    store.find("images/ruby.png").content_type.should eq("image/png")
  end

  {% for fixture, content_type in {"ruby.png" => "image/png", "sample.pdf" => "application/pdf"} %}
    it "recognizes extensionless {{ content_type.id }} after writing and listing it" do
      store = ({{ build.body }})
      content = FileStoreSpec.fixture({{ fixture }})
      file = store.write("media", content, content_type: {{ content_type }})

      file.content_type.should eq({{ content_type }})
      store.find("media").content_type.should eq({{ content_type }})
      store.list.first.content_type.should eq({{ content_type }})
      attachment = store.attachment("media")
      attachment.mime_type.should eq({{ content_type }})
      attachment.content.to_s.to_slice.should eq(content.to_slice)
    end
  {% end %}

  it "lists files by path, or those inside a folder" do
    store = ({{ build.body }})
    store.write("b.txt", "b")
    store.write("docs/a.md", "a")
    store.write("docs/deep/c.md", "c")
    store.write("docsy.txt", "not inside docs")

    store.list.map(&.path).should eq(%w[b.txt docs/a.md docs/deep/c.md docsy.txt])
    store.list("docs").map(&.path).should eq(%w[docs/a.md docs/deep/c.md])
    store.list("./docs/").map(&.path).should eq(%w[docs/a.md docs/deep/c.md])
    store.list("missing").should eq([] of CrystalLLM::StoredFile)
    store.map(&.path).should eq(store.list.map(&.path))
  end

  it "normalizes paths and refuses paths outside the store" do
    store = ({{ build.body }})
    store.write("./notes//plan.md", "x")

    store.read("notes/plan.md").should eq("x")
    expect_raises(ArgumentError, /not a path inside/) { store.write("../escape.txt", "x") }
    expect_raises(ArgumentError) { store.read("notes/../../etc/passwd") }
  end

  it "raises FileNotFoundError for a missing file" do
    store = ({{ build.body }})

    expect_raises(CrystalLLM::FileNotFoundError, /missing.txt/) { store.read("missing.txt") }
    expect_raises(CrystalLLM::FileNotFoundError) { store.text("missing.txt") }
  end

  it "reads text through the converters and keeps the conversion" do
    store = ({{ build.body }})
    store.write("notes/plan.md", "# Plan\n\nShip the ORCHID-97 release")
    config = CrystalLLM::Configuration.new
    calls = 0
    config.file_converters["text/markdown"] = ->(attachment : CrystalLLM::Attachment) { calls += 1; nil }

    2.times { store.text("notes/plan.md", config: config).not_nil!.should contain("ORCHID-97") }
    calls.should eq(1)
  end

  it "converts a file again once it changes" do
    store = ({{ build.body }})
    store.write("notes.md", "first")
    store.text("notes.md").should eq("first")

    store.write("notes.md", "second version")
    store.text("notes.md").should eq("second version")
  end

  it "returns a file as an attachment" do
    store = ({{ build.body }})
    store.write("notes.md", "hello")

    attachment = store.attachment("notes.md")
    {attachment.filename, attachment.mime_type, attachment.content}.should eq({"notes.md", "text/markdown", "hello"})
  end

  it "keeps an attachment under its name, reusing the same content and numbering other content" do
    store = ({{ build.body }})
    first = store.store_attachment(CrystalLLM::Attachment.new(IO::Memory.new("one"), filename: "report.txt"))
    again = store.store_attachment(CrystalLLM::Attachment.new(IO::Memory.new("one"), filename: "report.txt"))
    other = store.store_attachment(CrystalLLM::Attachment.new(IO::Memory.new("two"), filename: "report.txt"))
    third = store.store_attachment(CrystalLLM::Attachment.new(IO::Memory.new("three"), filename: "../report.txt"))

    [first, again, other, third].map(&.path).should eq(%w[report.txt report.txt report-2.txt report-3.txt])
    store.read("report-2.txt").should eq("two")
  end

  it "numbers an attachment named like a folder instead of writing over it" do
    store = ({{ build.body }})
    store.write("reports/q3.pdf", "x")

    file = store.store_attachment(FileStoreSpec.attachment("new", "reports"))

    file.path.should eq("reports-2")
    store.read("reports/q3.pdf").should eq("x")
  end

  it "yields only the attachments it writes" do
    store = ({{ build.body }})
    written = [] of String
    2.times do
      store.store_attachment(CrystalLLM::Attachment.new(IO::Memory.new("one"), filename: "a.txt")) { |file| written << file.path }
    end

    written.should eq(["a.txt"])
  end
end

# Stores that keep their lock in the process, Memory and Directory, take it
# for every write and delete, so a direct write never lands between a
# tool's check and its write. Fibers stand in for ruby_llm's threads.
macro it_behaves_like_a_file_store_that_writes_under_its_lock(&build)
  it "keeps both contents when same-name attachments contend for the lock" do
    store = ({{ build.body }})
    contents = %w[first second]
    files = FileStoreSpec.contend_for_lock(store, 2) do |index|
      store.store_attachment(FileStoreSpec.attachment(contents[index], "report.txt"))
    end

    files.map(&.path).sort!.should eq(%w[report-2.txt report.txt])
    files.map { |file| store.read(file.path) }.should eq(contents)
  end

  it "writes an identical attachment once when two callers contend for the lock" do
    store = ({{ build.body }})
    writes = [] of String
    files = FileStoreSpec.contend_for_lock(store, 2) do
      store.store_attachment(FileStoreSpec.attachment("same", "report.txt")) { |file| writes << file.path }
    end

    files.map(&.path).should eq(%w[report.txt report.txt])
    writes.size.should eq(1)
  end

  it "reuses a stored attachment without taking the lock" do
    store = ({{ build.body }})
    file = store.store_attachment(FileStoreSpec.attachment("same", "report.txt"))
    reused = Channel(String).new(1)

    store.with_lock do
      spawn { reused.send(store.store_attachment(FileStoreSpec.attachment("same", "report.txt")).path) }
      FileStoreSpec.receive(reused).should eq(file.path)
    end
  end

  it "releases the store lock before notifying the attachment writer" do
    store = ({{ build.body }})
    contents = Channel(String).new(1)

    store.store_attachment(FileStoreSpec.attachment("example", "report.txt")) do |file|
      spawn { contents.send(store.with_lock { store.read(file.path) }) }
      FileStoreSpec.receive(contents).should eq("example")
    end
  end

  it "waits for its lock to write or delete" do
    store = ({{ build.body }})
    store.write("notes.md", "one")
    locked = Channel(Nil).new
    done = Channel(Nil).new
    spawn do
      store.with_lock do
        locked.send(nil)
        sleep 0.2.seconds
        store.write("notes.md", "held")
      end
      done.send(nil)
    end
    locked.receive
    store.write("notes.md", "waited")
    done.receive

    store.read("notes.md").should eq("waited")
  end
end

# What a store that keeps files outside the process does with an IO: it
# copies it in chunks instead of reading it into a String.
macro it_behaves_like_a_file_store_that_streams_what_it_writes(&build)
  it "writes an IO in chunks" do
    store = ({{ build.body }})
    png = FileStoreSpec.fixture_path("ruby.png")
    file = File.open(png) do |io|
      reader = FileStoreSpec::ChunkedReader.new(io)
      store.write("logo", reader).tap { reader.reads.should be > 0 }
    end

    {file.byte_size, file.content_type}.should eq({File.size(png), "image/png"})
    store.read("logo").to_slice.should eq(File.read(png).to_slice)
  end

  it "writes an IO that cannot rewind" do
    store = ({{ build.body }})
    reader, writer = IO.pipe
    writer.print("streamed")
    writer.close

    begin
      store.write("notes.txt", reader).byte_size.should eq(8)
      store.read("notes.txt").should eq("streamed")
    ensure
      reader.close
    end
  end

  it "writes an object that only reads" do
    store = ({{ build.body }})
    store.write("notes.txt", FileStoreSpec::ReadOnly.new(IO::Memory.new("read only")))

    store.read("notes.txt").should eq("read only")
  end

  it "writes an IO from where it stands" do
    store = ({{ build.body }})
    io = IO::Memory.new("skip:kept")
    io.skip(5)

    store.write("notes.txt", io)

    store.read("notes.txt").should eq("kept")
  end
end
