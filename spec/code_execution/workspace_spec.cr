# ported from spec/ruby_llm/code_execution/workspace_spec.rb @ ruby_llm 2.2.3
# ruby_llm's stubs become real seams: a provider file is an Attachment of
# an UploadedFile, the store runs ruby_llm reads through `STORE_RUNS` are
# `Workspace.store_roots`, the `FileStore.digest` spies are a Workspace
# subclass that records each file it opens (a digest of a run's file reads
# it through an open file), and the `FileUtils.mkdir_p` failure is a TMPDIR
# that is a file, so the workspace's directory cannot be made. Files a run
# wrote are `IO::FileDescriptor`s, not `File`s, and a link that already
# exists raises File::AlreadyExistsError where Ruby raises Errno::EEXIST.
# Not ported: nothing.

require "../spec_helper"
require "../support/code_execution_helpers"
require "file_utils"

module WorkspaceSpec
  alias Workspace = CrystalLLM::CodeExecution::Workspace

  # A workspace that records the files it opens.
  class Recording < CrystalLLM::CodeExecution::Workspace
    class_getter opened = [] of String

    private def open_descriptor(path : String) : IO::FileDescriptor
      @@opened << path
      super
    end
  end

  def self.attachment(content : String, filename : String = "report.txt") : CrystalLLM::Attachment
    CodeExecutionSpec.attachment(content, filename)
  end

  # The files *attachments* give a run, by name.
  def self.copied(attachments : Array(CrystalLLM::Attachment)) : Hash(String, String)
    Workspace.open do |workspace|
      workspace.copy_in(attachments)
      Dir.children(workspace.inputs).sort.to_h do |name|
        {name, File.read(File.join(workspace.inputs, name))}
      end
    end
  end

  def self.temporary(prefix : String) : String
    path = File.tempname(prefix)
    Dir.mkdir(path)
    File.realpath(path)
  end

  # A store folder, a directory to mount, and *count* workspaces, removed
  # after the block.
  def self.with_store(count : Int32, &)
    root = temporary("crystal_llm-store")
    mount = temporary("crystal_llm-mount")
    roots = Array.new(count) { temporary("crystal_llm-workspace") }
    begin
      yield root, mount, File.join(root, "shared/data"), roots.map { |path| Workspace.new(path, attachments: false) }
    ensure
      FileUtils.rm_rf([root, mount] + roots)
    end
  end

  def self.with_outside(&)
    outside = temporary("crystal_llm-outside")
    begin
      yield outside
    ensure
      FileUtils.rm_rf(outside)
    end
  end
end

describe CrystalLLM::CodeExecution::Workspace do
  it "copies a store's files to the inputs at their paths" do
    store = CrystalLLM::FileStore::Memory.new
    files = [store.write("data/a.csv", "nested"), store.write("b.csv", "top")]

    WorkspaceSpec::Workspace.open do |workspace|
      workspace.copy_stored_inputs(store, files)

      File.read(File.join(workspace.directory, "attachments/data/a.csv")).should eq("nested")
      File.read(File.join(workspace.directory, "attachments/b.csv")).should eq("top")
    end
  end

  it "keeps both files that share a name, the newest under that name" do
    WorkspaceSpec.copied([WorkspaceSpec.attachment("first"), WorkspaceSpec.attachment("second")])
      .should eq({"report.txt" => "second", "report-2.txt" => "first"})
  end

  it "numbers past a name already taken" do
    files = [WorkspaceSpec.attachment("a"), WorkspaceSpec.attachment("b"), WorkspaceSpec.attachment("c", "report-2.txt")]

    WorkspaceSpec.copied(files).should eq({"report-2.txt" => "c", "report.txt" => "b", "report-3.txt" => "a"})
  end

  it "keeps the numbered name an earlier file moved to" do
    files = [WorkspaceSpec.attachment("a"), WorkspaceSpec.attachment("b"), WorkspaceSpec.attachment("c")]

    WorkspaceSpec.copied(files).should eq({"report-2.txt" => "a", "report-3.txt" => "b", "report.txt" => "c"})
  end

  it "names a file once, however often it is attached" do
    first = WorkspaceSpec.attachment("a")

    WorkspaceSpec::Workspace.input_names([first, WorkspaceSpec.attachment("b"), first]).values
      .should eq(%w[report-2.txt report.txt])
  end

  it "numbers past a name that differs only in case" do
    files = [WorkspaceSpec.attachment("a"), WorkspaceSpec.attachment("b"), WorkspaceSpec.attachment("c", "REPORT-2.TXT")]

    WorkspaceSpec.copied(files).should eq({"REPORT-2.TXT" => "c", "report-3.txt" => "a", "report.txt" => "b"})
  end

  it "reports the name a file ended up with, sharing one for equal content" do
    same = WorkspaceSpec.attachment("x", "Report.txt")
    twin = WorkspaceSpec.attachment("x", "report.txt")

    WorkspaceSpec::Workspace.input_names([same, twin]).values.should eq(%w[Report.txt Report.txt])
  end

  it "never numbers a file into a folder another input needs" do
    files = [WorkspaceSpec.attachment("a"), WorkspaceSpec.attachment("b"),
             WorkspaceSpec.attachment("c", "report-2.txt/part")]

    WorkspaceSpec::Workspace.open { |workspace| workspace.copy_in(files) }
    WorkspaceSpec::Workspace.input_names(files).values.sort
      .should eq(%w[report-2.txt/part report.txt report-3.txt].sort)
  end

  it "moves a numbered file out of a folder once, however many inputs the folder holds" do
    files = [WorkspaceSpec.attachment("a"), WorkspaceSpec.attachment("b"),
             WorkspaceSpec.attachment("c", "report-2.txt/part"), WorkspaceSpec.attachment("d", "report-2.txt/other")]

    WorkspaceSpec::Workspace.input_names(files).values
      .should eq(%w[report-3.txt report.txt report-2.txt/part report-2.txt/other])
  end

  it "leaves provider files out of the names" do
    file = CrystalLLM::Attachment.new(CrystalLLM::UploadedFile.new(id: "file_123", provider: "anthropic",
      filename: "report.txt"))

    WorkspaceSpec::Workspace.input_names([file]).should be_empty
  end

  it "numbers a file with no extension" do
    WorkspaceSpec.copied([WorkspaceSpec.attachment("a", "notes"), WorkspaceSpec.attachment("b", "notes")])
      .should eq({"notes" => "b", "notes-2" => "a"})
  end

  it "copies the same file attached twice once" do
    WorkspaceSpec.copied([WorkspaceSpec.attachment("same"), WorkspaceSpec.attachment("same")])
      .should eq({"report.txt" => "same"})
  end

  describe "mounts in a store folder" do
    it "keeps a link until the last run using it ends, then removes it with its folders" do
      WorkspaceSpec.with_store(2) do |root, mount, link, (first, second)|
        first.mount({"shared/data" => mount}, into: root).should eq([mount])
        second.mount({"shared/data" => mount}, into: root).should eq([mount])

        first.remove_links
        File.symlink?(link).should be_true

        second.remove_links
        Dir.children(root).should be_empty
        WorkspaceSpec::Workspace.store_roots.should_not contain(root)
      end
    end

    it "mounts into a folder the store already has" do
      WorkspaceSpec.with_store(1) do |root, mount, _link, (workspace)|
        FileUtils.mkdir_p(File.join(root, "shared"))

        workspace.mount({"shared/data" => mount}, into: root).should eq([mount])
        workspace.remove_links

        Dir.children(root).should eq(["shared"])
      end
    end

    it "leaves out a mount where a link leads somewhere else" do
      WorkspaceSpec.with_store(1) do |root, mount, link, (workspace)|
        FileUtils.mkdir_p(File.dirname(link))
        File.symlink(root, link)

        workspace.mount({"shared/data" => mount}, into: root).should be_empty
        workspace.unmounted.should eq(["shared/data"])
        workspace.remove_links
      end
    end

    it "keeps mounts in its own directory out of the store runs" do
      WorkspaceSpec.with_store(1) do |_root, mount, _link, (workspace)|
        workspace.mount({"data" => mount})

        expect_raises(File::AlreadyExistsError) { workspace.mount({"data" => mount}) }
        WorkspaceSpec::Workspace.store_roots.should_not contain(workspace.directory)
      end
    end

    it "leaves a link it did not place" do
      WorkspaceSpec.with_store(1) do |root, mount, link, (workspace)|
        FileUtils.mkdir_p(File.dirname(link))
        File.symlink(mount, link)

        workspace.mount({"shared/data" => mount}, into: root).should eq([mount])
        workspace.unmounted.should be_empty
        workspace.remove_links

        File.symlink?(link).should be_true
      end
    end

    it "keeps its hands off a link the code replaced" do
      WorkspaceSpec.with_store(1) do |root, mount, link, (workspace)|
        workspace.mount({"shared/data" => mount}, into: root)
        File.delete(link)
        File.symlink(root, link)

        workspace.remove_links

        File.readlink(link).should eq(root)
      end
    end

    it "leaves a later run alone once the earlier ones have ended" do
      WorkspaceSpec.with_store(2) do |root, mount, link, (first, second)|
        first.mount({"shared/data" => mount}, into: root)
        first.remove_links
        second.mount({"shared/data" => mount}, into: root)

        File.readlink(link).should eq(mount)
        second.remove_links
      end
    end

    it "does nothing for a run that placed nothing in a store" do
      WorkspaceSpec.with_store(1) do |_root, _mount, _link, (workspace)|
        roots = WorkspaceSpec::Workspace.store_roots

        workspace.remove_links

        # Crystal's store roots are Strings: no run is filed under nil.
        WorkspaceSpec::Workspace.store_roots.should eq(roots)
      end
    end

    it "never places a mount through a link to somewhere else" do
      WorkspaceSpec.with_store(1) do |root, mount, _link, (workspace)|
        WorkspaceSpec.with_outside do |outside|
          FileUtils.mkdir_p(File.join(outside, "b"))
          File.symlink(outside, File.join(root, "a"))

          workspace.mount({"a/b/c" => mount}, into: root).should be_empty

          Dir.children(File.join(outside, "b")).should be_empty
          workspace.unmounted.should eq(["a/b/c"])
          workspace.remove_links
        end
      end
    end

    it "does not count a link reached through a link as already there" do
      WorkspaceSpec.with_store(1) do |root, mount, _link, (workspace)|
        WorkspaceSpec.with_outside do |outside|
          File.symlink(mount, File.join(outside, "c"))
          File.symlink(outside, File.join(root, "a"))

          workspace.mount({"a/c" => mount}, into: root).should be_empty
          workspace.remove_links
        end
      end
    end
  end

  it "skips an oversized changed copy without reading it" do
    WorkspaceSpec::Recording.open do |workspace|
      path = File.join(workspace.directory, "big.bin")
      File.write(path, "x" * 200)
      WorkspaceSpec::Recording.opened.clear

      files, skipped = workspace.outputs(max_files: 10, max_size: 100,
        unchanged: {"big.bin" => {10_i64, "copied digest"}})

      WorkspaceSpec::Recording.opened.should be_empty
      files.should be_empty
      skipped.should eq(["big.bin (larger than 100 bytes)"])
    end
  end

  it "leaves out an oversized copy the run did not change" do
    WorkspaceSpec::Workspace.open do |workspace|
      content = "x" * 200
      File.write(File.join(workspace.directory, "big.bin"), content)
      unchanged = {"big.bin" => {200_i64, CrystalLLM::FileStore.digest(content)}}

      workspace.outputs(max_files: 10, max_size: 100, unchanged: unchanged)
        .should eq({[] of CrystalLLM::Attachment, [] of String})
    end
  end

  it "returns a copy the run changed without changing its size" do
    WorkspaceSpec::Workspace.open do |workspace|
      File.write(File.join(workspace.directory, "a.txt"), "new")
      unchanged = {"a.txt" => {3_i64, CrystalLLM::FileStore.digest("old")}}

      files, _ = workspace.outputs(max_files: 10, max_size: 100, unchanged: unchanged)

      files.map(&.filename).should eq(["a.txt"])
    end
  end

  it "opens the files a run wrote instead of reading them" do
    WorkspaceSpec::Workspace.open do |workspace|
      File.write(File.join(workspace.directory, "a.bin"), "x" * 200)

      files, _ = workspace.outputs(max_files: 10, max_size: 1000)

      files.each { |file| file.source.should be_a(IO::FileDescriptor) }
      files.first.content.should eq("x" * 200)
    end
  end

  it "closes the files it opened when the run ends" do
    files = WorkspaceSpec::Workspace.open do |workspace|
      File.write(File.join(workspace.directory, "a.bin"), "x")
      workspace.outputs(max_files: 10, max_size: 100)[0]
    end

    files.should_not be_empty
    files.each { |file| file.source.as(IO::FileDescriptor).closed?.should be_true }
  end

  it "raises what stopped a workspace from being made" do
    CodeExecutionSpec.with_directory do |directory|
      blocker = File.join(directory, "not-a-directory")
      File.write(blocker, "")
      previous = ENV["TMPDIR"]?
      ENV["TMPDIR"] = blocker
      begin
        expect_raises(File::Error) { WorkspaceSpec::Workspace.open { nil } }
      ensure
        previous ? (ENV["TMPDIR"] = previous) : ENV.delete("TMPDIR")
      end
    end
  end

  it "compares a copy it gave the run without reading it into memory" do
    WorkspaceSpec::Recording.open do |workspace|
      path = File.join(workspace.directory, "a.txt")
      File.write(path, "old")
      unchanged = {"a.txt" => {3_i64, CrystalLLM::FileStore.digest("old")}}
      WorkspaceSpec::Recording.opened.clear

      workspace.outputs(max_files: 10, max_size: 100, unchanged: unchanged)
        .should eq({[] of CrystalLLM::Attachment, [] of String})
      WorkspaceSpec::Recording.opened.should eq([path])
    end
  end

  it "reports an output whose name is not valid UTF-8 as skipped" do
    WorkspaceSpec::Workspace.open do |workspace|
      File.write(File.join(workspace.directory, "bad\xFFname.txt"), "x")
      File.write(File.join(workspace.directory, "kept.txt"), "y")

      files, skipped = workspace.outputs(max_files: 10, max_size: 100)

      files.map(&.filename).should eq(["kept.txt"])
      skipped.should eq(["bad�name.txt (name is not valid UTF-8)"])
    end
  end
end
