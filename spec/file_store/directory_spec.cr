# ported from spec/ruby_llm/file_store/directory_spec.rb @ ruby_llm 2.3.0
# Each example gets a temporary folder, removed afterwards. Not ported,
# because each stubs a method of Ruby's File, Find, or SecureRandom to change
# the folder at an exact moment, which Crystal cannot do:
# - "never writes through a link at its temporary name" (the temporary file
#   is opened with O_CREAT | O_EXCL, which refuses a link there);
# - "writes through a hidden temporary file, which listings never show";
# - the four examples of "when the folder changes while it is listed";
# - "uses the file name without opening files whose type is known";
# - "sniffs unknown types without reading the whole file into a string";
# - "does not sniff a file replaced by a symbolic link before opening it";
# - "does not wait on a file replaced by a named pipe before opening it";
# - the three examples of File::NONBLOCK and File::NOFOLLOW as Windows has
#   them (the store always opens with O_NOFOLLOW and O_NONBLOCK).
# "keeps listing other files when an unknown file cannot be opened" makes
# the file unreadable with chmod where ruby_llm stubs File.open.
# "writes binary content whatever the default encoding" has no counterpart:
# Crystal has no default encoding.

require "../spec_helper"
require "../support/file_store_contract"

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
