# ported from spec/ruby_llm/chat_code_execution_file_store_spec.rb @ ruby_llm 2.3.0
# Chats run on the scripted provider's models (`ChatSpec.script`). Where
# ruby_llm stubs a store's methods, the store is a FileStore::Memory
# subclass that does what the stub does: refuses to keep attachments,
# records what `write` is given, or fills up. ruby_llm's `run_code(**)`
# becomes `run_code(files:)`.
# A run that a tool timeout stops waits in `Support::Cancellation.pause`,
# since nothing stops a fiber that sleeps.
# "keeps the report when it cannot read back a file the run changed" stubs
# FileStore::Directory#read to raise; a spec cannot subclass
# FileStore::Directory (the subclass makes the type virtual for every spec
# built with it), so the store is one in memory that loses what it writes.

require "./spec_helper"
require "./support/code_execution_helpers"

module ChatCodeExecutionFileStoreSpec
  # What the sandbox saw in a run.
  class Seen
    property files : Array(String)? = nil
    property attachments : Hash(String, String)? = nil
    property templates : Bool? = nil
    property shared : Bool? = nil
    property directory : String? = nil
    property writable : Array(String)? = nil
    property run_dir : String? = nil
    property sales : String? = nil
    property attachments_folder : Bool? = nil

    def empty? : Bool
      files.nil? && attachments.nil? && templates.nil? && directory.nil?
    end
  end

  # A store that cannot keep attachments.
  class FullStore < CrystalLLM::FileStore::Memory
    def store_attachment(attachment : CrystalLLM::Attachment, & : CrystalLLM::StoredFile ->) : CrystalLLM::StoredFile
      raise CrystalLLM::FileStoreFullError.new("full")
    end
  end

  # A store that records what `write` is given.
  class RecordingStore < CrystalLLM::FileStore::Memory
    getter written = [] of {String, String}

    def write(path : String, content : String | IO, content_type : String? = nil) : CrystalLLM::StoredFile
      @written << {path, content.class.name}
      super
    end
  end

  # A store that has no room for out/chart.svg.
  class FillingStore < CrystalLLM::FileStore::Memory
    def write(path : String, content : String | IO, content_type : String? = nil) : CrystalLLM::StoredFile
      raise CrystalLLM::FileStoreFullError.new("The files are full.") if path == "out/chart.svg"

      super
    end
  end

  # A store that gives no digests, as most do not, and loses its files once
  # told to.
  class LosingStore < CrystalLLM::FileStore::Memory
    property? losing = false

    def read(path : String) : String
      losing? ? raise(CrystalLLM::FileNotFoundError.new("gone")) : super
    end

    def write(path : String, content : String | IO, content_type : String? = nil) : CrystalLLM::StoredFile
      file = super
      CrystalLLM::StoredFile.new(path: file.path, byte_size: file.byte_size, content_type: file.content_type,
        updated_at: file.updated_at)
    end
  end

  # The sandbox of a store without a folder.
  def self.copying_sandbox(seen : Seen) : FakeSandbox
    FakeSandbox.new(handler: CodeExecutionSpec.handler do |run|
      directory = run.directory.not_nil!
      seen.files = CodeExecutionSpec.files_in(directory)
      attachments = File.realpath(File.join(directory, "attachments"))
      seen.attachments = CodeExecutionSpec.files_in(attachments).to_h do |path|
        {path, File.read(File.join(attachments, path))}
      end
      seen.templates = File.symlink?(File.join(directory, "templates"))
      File.write(File.join(directory, "notes.md"), "changed") if File.exists?(File.join(directory, "notes.md"))
      Dir.mkdir_p(File.join(directory, "out"))
      File.write(File.join(directory, "out/chart.svg"), "<svg/>")
      File.delete?(File.join(directory, "keep.txt"))
      FakeSandbox.result(stdout: "done")
    end)
  end

  # A chat with a store without a folder, holding four files.
  def self.copying_chat(seen : Seen, store : CrystalLLM::FileStore = CrystalLLM::FileStore::Memory.new) : CrystalLLM::Chat
    chat = CodeExecutionSpec.chat(copying_sandbox(seen)).with_code_execution.with_file_store(store)
    files = chat.file_store.not_nil!
    files.write("notes.md", "original")
    files.write("keep.txt", "kept")
    files.write("data/a.csv", "a,b\n")
    files.write("data/b.csv", "c,d\n")
    chat
  end

  # The sandbox of a store in a folder.
  def self.folder_sandbox(seen : Seen) : FakeSandbox
    FakeSandbox.new(handler: CodeExecutionSpec.handler do |run|
      directory = run.directory.not_nil!
      seen.directory = directory
      seen.writable = run.writable
      seen.run_dir = run.env["RUN_DIR"]
      seen.templates = File.symlink?(File.join(directory, "templates"))
      seen.shared = File.symlink?(File.join(directory, "shared/templates"))
      File.write(File.join(directory, "notes.md"), "changed")
      Dir.mkdir_p(File.join(directory, "out"))
      File.write(File.join(directory, "out/chart.svg"), "<svg/>")
      File.write(File.join(directory, ".hidden"), "x")
      File.delete(File.join(directory, "keep.txt"))
      FakeSandbox.result(stdout: "done")
    end)
  end

  # Yields a chat whose store is a folder holding three files, and the store.
  def self.with_folder_chat(seen : Seen, &)
    CodeExecutionSpec.with_directory("crystal_llm-store") do |root|
      store = CrystalLLM::FileStore::Directory.new(root)
      chat = CodeExecutionSpec.chat(folder_sandbox(seen)).with_code_execution.with_file_store(store)
      store.write("notes.md", "original")
      store.write("keep.txt", "kept")
      store.write("same.csv", "a,b\n")
      yield chat, store, root
    end
  end

  def self.attach(chat : CrystalLLM::Chat, name : String, content : String) : Nil
    chat.add_message(role: :user, content: "Here", attachments: [CodeExecutionSpec.attachment(content, name)])
  end

  def self.run_code(chat : CrystalLLM::Chat, files : Array(String)? = nil) : CrystalLLM::ToolResult
    tool = CodeExecutionSpec.tool(chat)
    files ? tool.call(language: "ruby", code: "puts 1", files: files) : tool.call(language: "ruby", code: "puts 1")
  end

  # Runs code that writes two files and is stopped by the tool timeout.
  def self.run_slow_code(chat : CrystalLLM::Chat) : Nil
    chat.with_code_execution(sandbox: FakeSandbox.new(handler: CodeExecutionSpec.handler do |run|
      File.write(File.join(run.directory.not_nil!, "a.txt"), "x")
      File.write(File.join(run.directory.not_nil!, "b.txt"), "x")
      CrystalLLM::Support::Cancellation.pause(5.0)
      FakeSandbox.result
    end)).with_tool_options(timeout: 0.2)
    call = CrystalLLM::ToolCall.new(id: "call_1", name: "run_code",
      arguments: {"language" => JSON::Any.new("ruby"), "code" => JSON::Any.new("1")})
    ChatSpec.script(CrystalLLM::Message.new(role: :assistant, content: "", tool_calls: [call]),
      ChatSpec.answer("done"))
    chat.ask("Run it")
  end
end

private alias S = ChatCodeExecutionFileStoreSpec
private alias CE = CodeExecutionSpec

describe CrystalLLM::Chat do
  describe "with a store without a folder" do
    it "copies in nothing unless the model names files, and has an empty attachments folder" do
      seen = S::Seen.new
      chat = S.copying_chat(seen)

      S.run_code(chat)

      seen.files.should eq([] of String)
      seen.attachments.should eq({} of String => String)
    end

    it "gives every run the conversation's files in attachments, and only those" do
      seen = S::Seen.new
      chat = S.copying_chat(seen)
      S.attach(chat, "sales.csv", "a,b\n")

      S.run_code(chat)

      seen.attachments.should eq({"sales.csv" => "a,b\n"})
      seen.files.should eq([] of String)
      chat.file_store.not_nil!.read("sales.csv").should eq("a,b\n")
    end

    it "finds an attachment at the path list_files shows, as it is in the store now" do
      seen = S::Seen.new
      chat = S.copying_chat(seen)
      store = chat.file_store.not_nil!
      S.attach(chat, "sales.csv", "first")
      S.attach(chat, "sales.csv", "second")
      S.run_code(chat)
      seen.attachments.should eq({"sales.csv" => "first", "sales-2.csv" => "second"})
      store.list.map(&.path).should contain("sales.csv")
      store.list.map(&.path).should contain("sales-2.csv")

      store.write("sales.csv", "edited")
      store.delete("sales-2.csv")
      S.run_code(chat)

      seen.attachments.should eq({"sales.csv" => "edited"})
    end

    it "reports only what the run wrote, not the attachments it was given" do
      seen = S::Seen.new
      chat = S.copying_chat(seen)
      written = [] of String
      chat.after_file_write { |file| written << file.path }
      S.attach(chat, "sales.csv", "a,b\n")

      report = CE.report(S.run_code(chat))

      report["files"].should eq(JSON.parse(%(["out/chart.svg"])))
      written.should eq(%w[sales.csv out/chart.svg])
    end

    it "leaves out a file only read_file showed" do
      seen = S::Seen.new
      chat = S.copying_chat(seen)
      call = CrystalLLM::ToolCall.new(id: "read_1", name: "read_file", arguments: {"path" => JSON::Any.new("private.txt")})
      chat.add_message(role: :assistant, content: "", tool_calls: [call])
      chat.add_message(role: :tool, content: "read", tool_call_id: call.id,
        attachments: [CE.attachment("someone else", "shown.txt")])

      S.run_code(chat)

      seen.attachments.should eq({} of String => String)
      chat.file_store.not_nil!.exist?("shown.txt").should be_false
    end

    it "tells a read_file result from a question when the read has no id" do
      seen = S::Seen.new
      chat = S.copying_chat(seen)
      S.attach(chat, "sales.csv", "a,b\n")
      call = CrystalLLM::ToolCall.new(id: nil, name: "read_file", arguments: {"path" => JSON::Any.new("private.txt")})
      chat.add_message(role: :assistant, content: "", tool_calls: {"read" => call})
      chat.add_message(role: :tool, content: "read", attachments: [CE.attachment("someone else", "shown.txt")])

      S.run_code(chat)

      seen.attachments.not_nil!.keys.should eq(%w[sales.csv])
    end

    it "runs without an attachment the store cannot keep" do
      seen = S::Seen.new
      chat = S.copying_chat(seen, S::FullStore.new)
      S.attach(chat, "sales.csv", "a,b\n")

      logged = capture_log { CE.report(S.run_code(chat))["stdout"].should eq("done") }

      seen.attachments.should eq({} of String => String)
      logged.scan("Could not keep an attachment").size.should eq(1)
    end

    it "refuses a name in the attachments folder, which every run has" do
      seen = S::Seen.new
      chat = S.copying_chat(seen)
      S.attach(chat, "sales.csv", "a,b\n")

      CE.error(S.run_code(chat, ["attachments/sales.csv"]))
        .should eq("attachments/sales.csv is in the read-only folder attachments, which every run has")
      CE.error(S.run_code(chat, ["attachments"])).to_s.should contain("read-only folder attachments")
      seen.empty?.should be_true
    end

    it "copies in the files named, and every file in a folder named" do
      seen = S::Seen.new
      chat = S.copying_chat(seen)

      S.run_code(chat, %w[notes.md keep.txt data])

      seen.files.should eq(%w[data/a.csv data/b.csv keep.txt notes.md])
    end

    it "saves what the run wrote or changed, lists the paths, and returns no attachments" do
      seen = S::Seen.new
      chat = S.copying_chat(seen)
      store = chat.file_store.not_nil!
      written = [] of String
      chat.after_file_write { |file| written << file.path }

      result = S.run_code(chat, %w[notes.md keep.txt data])

      result.should be_a(String)
      report = CE.report(result)
      report["stdout"].should eq("done")
      report["files"].should eq(JSON.parse(%(["notes.md", "out/chart.svg"])))
      store.read("notes.md").should eq("changed")
      store.read("out/chart.svg").should eq("<svg/>")
      store.read("keep.txt").should eq("kept")
      written.should eq(%w[notes.md out/chart.svg])
    end

    it "hands the store each file the run wrote as an IO, not a String" do
      seen = S::Seen.new
      store = S::RecordingStore.new
      chat = S.copying_chat(seen, store)
      store.written.clear

      S.run_code(chat, %w[notes.md])

      store.written.should contain({"out/chart.svg", "IO::FileDescriptor"})
      store.written.should contain({"notes.md", "IO::FileDescriptor"})
    end

    it "tells the model when a run changed a file it had read" do
      seen = S::Seen.new
      chat = S.copying_chat(seen)
      chat.tools["read_file"].call(path: "notes.md")
      chat.tools["read_file"].call(path: "keep.txt")

      report = CE.report(S.run_code(chat, %w[notes.md keep.txt]))

      report["read_again"].should eq("This run changed files you had read: notes.md. Read them before you edit them.")
    end

    it "keeps the report when it cannot read back a file the run changed" do
      store = S::LosingStore.new
      sandbox = FakeSandbox.new(handler: CE.handler do |run|
        File.write(File.join(run.directory.not_nil!, "notes.md"), "changed")
        store.losing = true
        FakeSandbox.result(stdout: "done")
      end)
      chat = CE.chat(sandbox).with_code_execution.with_file_store(store)
      store.write("notes.md", "original")
      chat.tools["read_file"].call(path: "notes.md")

      report = CE.report(S.run_code(chat))

      report["stdout"].should eq("done")
      report["read_again"].as_s.should contain("notes.md")
    end

    it "says nothing about files the model has not read" do
      chat = S.copying_chat(S::Seen.new)

      CE.report(S.run_code(chat, %w[notes.md])).as_h.has_key?("read_again").should be_false
    end

    it "saves what fits when the store fills up, and tells the model what was left out" do
      chat = S.copying_chat(S::Seen.new, S::FillingStore.new)
      store = chat.file_store.not_nil!
      written = [] of String
      chat.after_file_write { |file| written << file.path }

      report = CE.report(S.run_code(chat, %w[notes.md]))

      report["stdout"].should eq("done")
      report["exit_code"].should eq(0)
      report["files"].should eq(JSON.parse(%(["notes.md"])))
      report["unsaved_files"].should eq(JSON.parse(%(["out/chart.svg"])))
      report["files_error"].should eq("The files are full.")
      report.as_h.has_key?("error").should be_false
      written.should eq(%w[notes.md])
      store.exist?("out/chart.svg").should be_false
    end

    it "refuses a name with no file, a path that leaves the store, and a file under a read-only folder" do
      CE.with_directory("crystal_llm-templates") do |templates|
        seen = S::Seen.new
        chat = S.copying_chat(seen)
        chat.with_code_execution(mounts: {"templates" => templates})

        CE.error(S.run_code(chat, ["missing.md"])).should eq("No file or folder missing.md in this chat's files. See list_files.")
        CE.error(S.run_code(chat, ["../etc/passwd"])).to_s.should contain("..")
        CE.error(S.run_code(chat, ["templates/mine.md"])).to_s.should contain("read-only folder templates")
        seen.empty?.should be_true
      end
    end

    it "offers files in the schema and tells the model to name them" do
      tool = CE.tool(S.copying_chat(S::Seen.new))
      schema = tool.parameters_schema.not_nil!

      schema["properties"].as_h.has_key?("files").should be_true
      schema["required"].as_a.should contain(JSON::Any.new("files"))
      tool.description.not_nil!.should contain("name it in files")
      tool.description.not_nil!.should contain("list_files")
      tool.description.not_nil!.should contain("attached to the conversation are in ./attachments (read-only)")
      schema["properties"]["files"]["description"].as_s.should contain("./attachments")
    end

    it "keeps mounted folders in their place" do
      CE.with_directory("crystal_llm-templates") do |templates|
        File.write(File.join(templates, "report.md"), "template")
        seen = S::Seen.new
        chat = S.copying_chat(seen)
        chat.with_code_execution(mounts: {"templates" => templates})

        S.run_code(chat)

        seen.templates.should be_true
      end
    end
  end

  describe "with a store in a folder" do
    it "tells the model when a run in the folder changed a file it had read" do
      S.with_folder_chat(S::Seen.new) do |chat, _store, _root|
        chat.tools["read_file"].call(path: "notes.md")

        CE.report(S.run_code(chat))["read_again"]
          .should eq("This run changed files you had read: notes.md. Read them before you edit them.")
        chat.tools["read_file"].call(path: "notes.md")
        chat.tools["edit_file"].call(path: "notes.md", old_text: "changed", new_text: "mine").as(String)
          .should start_with("Replaced 1")
      end
    end

    it "says nothing when a run in the folder rewrites a file it read with the same content" do
      S.with_folder_chat(S::Seen.new) do |chat, store, _root|
        store.write("notes.md", "changed")
        chat.tools["read_file"].call(path: "notes.md")

        CE.report(S.run_code(chat)).as_h.has_key?("read_again").should be_false
      end
    end

    it "runs in the store's folder, which it can change, and reports what it created or changed" do
      seen = S::Seen.new
      S.with_folder_chat(seen) do |chat, store, _root|
        written = [] of String
        chat.after_file_write { |file| written << file.path }

        report = CE.report(S.run_code(chat))

        seen.directory.should eq(store.root)
        seen.run_dir.should eq(store.root)
        seen.writable.not_nil!.should contain(store.root)
        report["stdout"].should eq("done")
        report["files"].should eq(JSON.parse(%(["notes.md", "out/chart.svg"])))
        written.should eq(%w[notes.md out/chart.svg])
        store.read("notes.md").should eq("changed")
        store.exist?("keep.txt").should be_false
      end
    end

    it "reports what a run wrote before the tool timeout stopped it" do
      S.with_folder_chat(S::Seen.new) do |chat, _store, _root|
        written = [] of String
        chat.after_file_write { |file| written << file.path }

        S.run_slow_code(chat)

        chat.messages.find!(&.tool_result?).content.to_s.should contain("0.2-second timeout")
        written.sort.should eq(%w[a.txt b.txt])
      end
    end

    it "keeps the timeout and tells every subscriber when one fails on a stopped run" do
      S.with_folder_chat(S::Seen.new) do |chat, _store, _root|
        written = [] of String
        chat.after_file_write do |file|
          written << file.path
          raise "subscriber failed"
        end

        S.run_slow_code(chat)

        chat.messages.find!(&.tool_result?).content.to_s.should contain("0.2-second timeout")
        written.sort.should eq(%w[a.txt b.txt])
      end
    end

    it "tells every subscriber, then raises the first failure, when a run finishes" do
      S.with_folder_chat(S::Seen.new) do |chat, _store, _root|
        written = [] of String
        chat.after_file_write do |file|
          written << file.path
          raise "#{file.path} failed"
        end

        expect_raises(Exception, "notes.md failed") { S.run_code(chat) }
        written.should eq(%w[notes.md out/chart.svg])
      end
    end

    it "raises a subscriber failure when a run finishes while the caller handles another error" do
      S.with_folder_chat(S::Seen.new) do |chat, _store, _root|
        chat.after_file_write { |file| raise "#{file.path} failed" }

        expect_raises(Exception, "notes.md failed") do
          raise "earlier failure"
        rescue
          S.run_code(chat)
        end
      end
    end

    it "names a file whose name is not valid UTF-8 as skipped, because the run already happened" do
      S.with_folder_chat(S::Seen.new) do |chat, _store, _root|
        written = [] of String
        chat.after_file_write { |file| written << file.path }
        chat.with_code_execution(sandbox: FakeSandbox.new(handler: CE.handler do |run|
          File.write(File.join(run.directory.not_nil!, "bad\xFFname.txt"), "x")
          File.write(File.join(run.directory.not_nil!, "kept.txt"), "y")
          FakeSandbox.result
        end))

        report = CE.report(S.run_code(chat))

        report["files"].should eq(JSON.parse(%(["kept.txt"])))
        report["skipped_files"].should eq(JSON.parse(%(["bad�name.txt (name is not valid UTF-8)"])))
        written.should eq(["kept.txt"])
      end
    end

    it "finds an attachment at its own path in the folder, with no attachments folder" do
      seen = S::Seen.new
      S.with_folder_chat(seen) do |chat, _store, _root|
        S.attach(chat, "sales.csv", "a,b\n")
        chat.with_code_execution(sandbox: FakeSandbox.new(handler: CE.handler do |run|
          seen.sales = File.read(File.join(run.directory.not_nil!, "sales.csv"))
          seen.attachments_folder = File.exists?(File.join(run.directory.not_nil!, "attachments"))
          FakeSandbox.result
        end))

        CE.report(S.run_code(chat)).as_h.has_key?("files").should be_false
        seen.sales.should eq("a,b\n")
        seen.attachments_folder.should be_false
      end
    end

    it "copies nothing and takes no files argument" do
      S.with_folder_chat(S::Seen.new) do |chat, _store, root|
        tool = CE.tool(chat)

        tool.parameters_schema.not_nil!["properties"].as_h.has_key?("files").should be_false
        tool.description.not_nil!.should contain("runs in the folder that holds this chat's files")
        tool.description.not_nil!.should contain("files attached to the conversation")
        Dir.children(root).sort.should eq(%w[keep.txt notes.md same.csv])
      end
    end

    it "links read-only folders into the store for the run, and removes them after" do
      CE.with_directory("crystal_llm-templates") do |templates|
        File.write(File.join(templates, "report.md"), "template")
        seen = S::Seen.new
        S.with_folder_chat(seen) do |chat, _store, root|
          chat.with_code_execution(mounts: {"shared/templates" => templates})

          S.run_code(chat)

          seen.shared.should be_true
          File.exists?(File.join(root, "shared")).should be_false
        end
      end
    end

    it "leaves a read-only folder out when the store has something at its path, and says so" do
      CE.with_directory("crystal_llm-templates") do |templates|
        seen = S::Seen.new
        S.with_folder_chat(seen) do |chat, store, _root|
          chat.with_code_execution(mounts: {"templates" => templates})
          store.write("templates/mine.md", "mine")

          report = CE.report(S.run_code(chat))

          seen.templates.should be_false
          report["unmounted"].as_s.should contain("templates")
          store.read("templates/mine.md").should eq("mine")
        end
      end
    end
  end
end
