# ported from spec/ruby_llm/file_store/directory_spec.rb @ ruby_llm 2.3.0
# Each example gets a temporary folder, removed afterwards. Where ruby_llm
# stubs a method of File to change the folder at an exact moment, the spec
# reopens Directory to run a hook before it visits or opens a path. Not
# ported: the two examples of File::NONBLOCK and of a link that is opened
# although File::NOFOLLOW is given, as on Windows (the store always opens with
# O_NOFOLLOW and O_NONBLOCK). "leaves out a hidden folder that vanishes and
# comes back" removes the folder before the walk reaches it. The files of
# "sniffs unknown types without reading the whole file" is too large to read.
# "keeps listing other files when an unknown file cannot be opened" makes
# the file unreadable with chmod where ruby_llm stubs File.open.
# "writes binary content whatever the default encoding" has no counterpart:
# Crystal has no default encoding.

require "../spec_helper"
require "../support/file_store_contract"

class CrystalLLM::FileStore::Directory
  class_property before_visit : Proc(String, Nil)? = nil
  class_property before_open : Proc(String, Nil)? = nil

  private def visit(path : String, files : Array(StoredFile)) : Nil
    @@before_visit.try(&.call(path))
    previous_def
  end

  private def open(full : String, flags : Int32, & : IO::FileDescriptor -> T) : T forall T
    @@before_open.try(&.call(full))
    previous_def(full, flags) { |io| yield io }
  end
end

# An IO that runs a block when it is read.
private class WatchedIO < IO
  def initialize(content : String, &@on_read : ->)
    @content = IO::Memory.new(content)
  end

  def read(slice : Bytes) : Int32
    @on_read.call
    @content.read(slice)
  end

  def write(slice : Bytes) : Nil
    raise IO::Error.new("read only")
  end
end

# Runs *change* once, just before the store looks at *path*.
private def change_before_visit(path : String, &change : ->) : Nil
  changed = false
  CrystalLLM::FileStore::Directory.before_visit = ->(visited : String) do
    unless changed || visited != path
      changed = true
      change.call
    end
    nil
  end
end

private def change_before_open(path : String, &change : ->) : Nil
  CrystalLLM::FileStore::Directory.before_open = ->(opened : String) { change.call if opened == path; nil }
end

private PNG_PATH = File.join(__DIR__, "../fixtures/ruby.png")

private def with_store(& : CrystalLLM::FileStore::Directory, String ->) : Nil
  FileStoreSpec.with_tempdir do |root|
    yield CrystalLLM::FileStore::Directory.new(root), File.realpath(root)
  end
end

# A store in a temporary folder that the examples of the contract leave
# behind: removed at exit.
private def contract_store : CrystalLLM::FileStore::Directory
  root = File.join(Dir.tempdir, "crystal_llm-files-#{Random::Secure.hex(8)}")
  at_exit { FileUtils.rm_rf(root) }
  CrystalLLM::FileStore::Directory.new(root)
end

describe CrystalLLM::FileStore::Directory do
  after_each do
    CrystalLLM::FileStore::Directory.before_visit = nil
    CrystalLLM::FileStore::Directory.before_open = nil
  end

  it_behaves_like_a_file_store { contract_store }
  it_behaves_like_a_file_store_that_writes_under_its_lock { contract_store }
  it_behaves_like_a_file_store_that_streams_what_it_writes { contract_store }

  it "creates its folder and keeps files in it" do
    FileStoreSpec.with_tempdir do |root|
      folder = File.join(root, "chats", "42")
      store = CrystalLLM::FileStore::Directory.new(folder)
      store.write("notes/plan.md", "x")

      File.read(File.join(folder, "notes/plan.md")).should eq("x")
      store.root.should eq(File.realpath(folder))
      store.local_root.should eq(store.root)
    end
  end

  it "converts new contents even when the size and modification time are unchanged" do
    with_store do |store, root|
      path = File.join(root, "report.txt")
      stamp = Time.unix(1_700_000_000)
      File.write(path, "old")
      File.touch(path, stamp)
      store.text("report.txt").should eq("old")

      File.write(path, "new")
      File.touch(path, stamp)
      store.text("report.txt").should eq("new")
    end
  end

  it "never writes through a link at its temporary name" do
    with_store do |store, root|
      outside = File.tempfile("crystal_llm-outside", &.print("safe"))
      linked = false
      CrystalLLM::FileStore::Directory.before_open = ->(path : String) do
        if path.ends_with?(".tmp")
          File.symlink(outside.path, path)
          linked = true
        end
        nil
      end

      expect_raises(File::AlreadyExistsError) { store.write("plan.md", "x") }
      linked.should be_true
      File.read(outside.path).should eq("safe")
      Dir.children(root).should be_empty
    ensure
      outside.try(&.delete)
    end
  end

  it "writes through a hidden temporary file, which listings never show" do
    with_store do |store, root|
      names = [] of String
      listed = [] of String
      content = WatchedIO.new("x") do
        names = Dir.children(File.join(root, "notes"))
        listed = store.list.map(&.path)
      end

      store.write("notes/plan.md", content)

      names.size.should eq(1)
      names.first.should match(/\A\.[0-9a-f]{32}\.tmp\z/)
      listed.should be_empty
      store.read("notes/plan.md").should eq("x")
    end
  end

  it "writes the longest name a filesystem allows" do
    with_store do |store, _root|
      name = "a" * 255

      store.write(name, "x").path.should eq(name)
    end
  end

  it "lists files someone put in the folder, leaving out hidden ones" do
    with_store do |store, root|
      Dir.mkdir_p(File.join(root, "in", ".git"))
      File.write(File.join(root, "in", "a.txt"), "a")
      File.write(File.join(root, "in", ".env"), "SECRET=1")
      File.write(File.join(root, "in", ".git", "config"), "x")

      store.list.map(&.path).should eq(["in/a.txt"])
      store.list("in/a.txt").map(&.path).should eq(["in/a.txt"])
    end
  end

  describe "when the folder changes while it is listed" do
    it "lists the other files when one is deleted" do
      with_store do |store, root|
        %w[a.txt b.txt c.txt].each { |name| store.write(name, name) }
        change_before_visit(File.join(root, "b.txt")) { File.delete(File.join(root, "b.txt")) }

        store.list.map(&.path).should eq(%w[a.txt c.txt])
      end
    end

    it "lists the other files when a write moves its temporary file into place" do
      with_store do |store, root|
        %w[a.txt c.txt].each { |name| store.write(name, name) }
        temporary = File.join(root, ".b.txt.tmp")
        File.write(temporary, "b")
        change_before_visit(temporary) { File.rename(temporary, File.join(root, "b.txt")) }

        paths = store.list.map(&.path)
        paths.should contain("a.txt")
        paths.should contain("c.txt")
      end
    end

    it "lists the other files when a folder is replaced by a file" do
      with_store do |store, root|
        %w[a.txt notes/plan.md].each { |name| store.write(name, name) }
        change_before_visit(File.join(root, "notes/plan.md")) do
          FileUtils.rm_r(File.join(root, "notes"))
          File.write(File.join(root, "notes"), "now a file")
        end

        store.list.map(&.path).should eq(["a.txt"])
      end
    end

    it "leaves out a hidden folder that vanishes and comes back" do
      with_store do |store, root|
        store.write("a.txt", "a")
        Dir.mkdir(File.join(root, ".cache"))
        File.write(File.join(root, ".cache/data.txt"), "cached")
        change_before_visit(File.join(root, ".cache")) { FileUtils.rm_r(File.join(root, ".cache")) }

        store.list.map(&.path).should eq(["a.txt"])
      end
    end
  end

  it "uses the file name without opening files whose type is known" do
    with_store do |store, _root|
      store.write("notes.txt", "notes")
      opened = [] of String
      CrystalLLM::FileStore::Directory.before_open = ->(path : String) { opened << path; nil }

      store.find("notes.txt").content_type.should eq("text/plain")
      store.list.first.content_type.should eq("text/plain")
      opened.should be_empty
    end
  end

  it "sniffs unknown types without reading the whole file" do
    with_store do |store, root|
      File.copy(PNG_PATH, File.join(root, "logo"))
      File.open(File.join(root, "logo"), "r+", &.truncate(64_i64 * 1024 ** 3))

      store.find("logo").content_type.should eq("image/png")
    end
  end

  it "never reads a file replaced by a symbolic link as it opens" do
    with_store do |store, root|
      outside = File.tempfile("crystal_llm-outside", &.print("secret"))
      full = File.join(root, "notes.txt")
      File.write(full, "notes")
      change_before_open(full) do
        File.delete(full)
        File.symlink(outside.path, full)
      end

      expect_raises(CrystalLLM::FileNotFoundError) { store.read("notes.txt") }
    ensure
      outside.try(&.delete)
    end
  end

  it "does not sniff a file replaced by a symbolic link before opening it" do
    with_store do |store, root|
      store.write("logo", "data")
      full = File.join(root, "logo")
      change_before_open(full) do
        File.delete(full)
        File.symlink(File.expand_path(PNG_PATH), full)
      end

      store.find("logo").content_type.should eq("application/octet-stream")
    end
  end

  it "does not wait on a file replaced by a named pipe before opening it" do
    pending!("mkfifo is not installed") unless Process.find_executable("mkfifo")
    with_store do |store, root|
      store.write("pipe", "data")
      full = File.join(root, "pipe")
      change_before_open(full) do
        File.delete(full)
        Process.run("mkfifo", [full]).success?.should be_true
      end

      store.find("pipe").content_type.should eq("application/octet-stream")
    end
  end

  it "identifies extensionless media put in the folder after reopening the store" do
    with_store do |_store, root|
      content = FileStoreSpec.fixture("ruby.png")
      File.write(File.join(root, "logo"), content)
      reopened = CrystalLLM::FileStore::Directory.new(root)

      reopened.find("logo").content_type.should eq("image/png")
      reopened.list.first.content_type.should eq("image/png")
      attachment = reopened.attachment("logo")
      attachment.mime_type.should eq("image/png")
      attachment.content.to_s.to_slice.should eq(content.to_slice)

      FileUtils.cp(FileStoreSpec.fixture_path("sample.pdf"), File.join(root, "logo"))
      reopened.find("logo").content_type.should eq("application/pdf")
    end
  end

  it "keeps listing other files when an unknown file cannot be opened" do
    with_store do |store, root|
      File.write(File.join(root, "unreadable"), "data")
      File.write(File.join(root, "notes.txt"), "notes")
      File.chmod(File.join(root, "unreadable"), 0o000)

      store.list.map { |file| {file.path, file.content_type} }
        .should eq([{"notes.txt", "text/plain"}, {"unreadable", "application/octet-stream"}])
      store.find("unreadable").content_type.should eq("application/octet-stream")
    end
  end

  it "never follows symbolic links" do
    with_store do |store, root|
      FileStoreSpec.with_tempdir("crystal_llm-outside") do |outside|
        File.write(File.join(outside, "secret.txt"), "secret")
        File.symlink(File.join(outside, "secret.txt"), File.join(root, "link.txt"))
        File.symlink(outside, File.join(root, "folder"))

        store.list.should be_empty
        store["link.txt"].should be_nil
        expect_raises(CrystalLLM::FileNotFoundError) { store.read("link.txt") }
        expect_raises(ArgumentError, /not inside/) { store.read("folder/secret.txt") }
      end
    end
  end

  it "never follows a link to a hidden folder inside it" do
    with_store do |store, root|
      Dir.mkdir_p(File.join(root, ".private"))
      File.write(File.join(root, ".private", "secret.txt"), "secret")
      File.symlink(File.join(root, ".private"), File.join(root, "alias"))

      expect_raises(ArgumentError, /not inside/) { store.read("alias/secret.txt") }
      expect_raises(ArgumentError, /not inside/) { store["alias/secret.txt"] }
      expect_raises(ArgumentError, /not inside/) { store.delete("alias/secret.txt") }
      File.read(File.join(root, ".private", "secret.txt")).should eq("secret")
    end
  end

  it "never follows a link to another folder inside it" do
    with_store do |store, root|
      store.write("reports/q3.txt", "q3")
      File.symlink(File.join(root, "reports"), File.join(root, "shortcut"))

      expect_raises(ArgumentError, /not inside/) { store.read("shortcut/q3.txt") }
      expect_raises(ArgumentError, /not inside/) { store.write("shortcut/q4.txt", "q4") }
      store.list.map(&.path).should eq(["reports/q3.txt"])
    end
  end

  it "replaces a link to a file that stands where a folder goes when writing" do
    with_store do |store, root|
      store.write("target.txt", "target")
      File.symlink(File.join(root, "target.txt"), File.join(root, "notes"))

      store.write("notes/plan.md", "plan")

      store.read("notes/plan.md").should eq("plan")
      store.read("target.txt").should eq("target")
    end
  end

  it "replaces a link in the way when writing, without touching its target" do
    with_store do |store, root|
      FileStoreSpec.with_tempdir("crystal_llm-outside") do |outside|
        File.symlink(outside, File.join(root, "folder"))
        File.symlink(File.join(outside, "target.txt"), File.join(root, "file.txt"))

        store.write("file.txt", "mine")

        File.symlink?(File.join(root, "file.txt")).should be_false
        File.exists?(File.join(outside, "target.txt")).should be_false
        expect_raises(ArgumentError, /not inside/) { store.write("folder/a.txt", "x") }
      end
    end
  end

  it "refuses hidden paths" do
    with_store do |store, _root|
      expect_raises(ArgumentError, /not inside/) { store.write(".env", "x") }
    end
  end

  it "replaces a file with a folder" do
    with_store do |store, _root|
      store.write("a", "file")
      store.write("a/b.txt", "inside")

      store.list.map(&.path).should eq(["a/b.txt"])
    end
  end

  it "refuses to write over a folder, keeping what is in it" do
    with_store do |store, root|
      store.write("a/b.txt", "inside")
      Dir.mkdir_p(File.join(root, "a/.git"))
      File.write(File.join(root, "a/.git/HEAD"), "hidden")

      expect_raises(ArgumentError, "a is a folder, not a file") { store.write("a", "file") }

      store.read("a/b.txt").should eq("inside")
      File.read(File.join(root, "a/.git/HEAD")).should eq("hidden")
    end
  end

  it "refuses to write over an empty folder" do
    with_store do |store, root|
      Dir.mkdir_p(File.join(root, "empty"))

      expect_raises(ArgumentError, /is a folder/) { store.write("empty", "file") }
    end
  end

  it "replaces a link to a folder, leaving the folder" do
    with_store do |store, root|
      FileStoreSpec.with_tempdir("crystal_llm-outside") do |outside|
        File.symlink(outside, File.join(root, "link"))

        store.write("link", "mine")

        store.read("link").should eq("mine")
        Dir.exists?(outside).should be_true
      end
    end
  end

  it "refuses to delete an empty folder with delete, and removes it with delete_folder" do
    with_store do |store, root|
      Dir.mkdir_p(File.join(root, "empty"))

      expect_raises(ArgumentError, /empty is a folder/) { store.delete("empty") }
      store.delete_folder("empty").should eq([] of CrystalLLM::StoredFile)
      File.exists?(File.join(root, "empty")).should be_false
    end
  end

  it "deletes a link in a folder without touching its target" do
    with_store do |store, root|
      FileStoreSpec.with_tempdir("crystal_llm-outside") do |outside|
        File.write(File.join(outside, "keep.txt"), "safe")
        store.write("reports/q3.md", "Q3")
        File.symlink(outside, File.join(root, "reports", "link"))

        store.delete_folder("reports").map(&.path).should eq(%w[reports/q3.md])
        File.read(File.join(outside, "keep.txt")).should eq("safe")
        File.exists?(File.join(root, "reports")).should be_false
      end
    end
  end

  it "leaves a link to a folder, and its target, alone" do
    with_store do |store, root|
      FileStoreSpec.with_tempdir("crystal_llm-outside") do |outside|
        File.write(File.join(outside, "keep.txt"), "safe")
        File.symlink(outside, File.join(root, "link"))

        store.delete_folder("link").should eq([] of CrystalLLM::StoredFile)
        File.read(File.join(outside, "keep.txt")).should eq("safe")
      end
    end
  end

  it "refuses to delete a hidden folder" do
    with_store do |store, root|
      Dir.mkdir_p(File.join(root, ".git"))

      expect_raises(ArgumentError, /not inside/) { store.delete_folder(".git") }
      File.exists?(File.join(root, ".git")).should be_true
    end
  end

  it "shortens an attachment name too long for the file system, keeping its extension and number" do
    with_store do |store, _root|
      files = %w[one two].map { |content| store.store_attachment(FileStoreSpec.attachment(content, "#{"日" * 90}.txt")) }

      files.map(&.path).should eq(["#{"日" * 83}.txt", "#{"日" * 83}-2.txt"])
      files.map { |file| store.read(file.path) }.should eq(%w[one two])
    end
  end

  it "shortens an attachment name that is one long extension" do
    with_store do |store, _root|
      file = store.store_attachment(FileStoreSpec.attachment("x", "a.#{"b" * 300}"))

      file.path.should eq("a.#{"b" * 253}")
    end
  end
end
