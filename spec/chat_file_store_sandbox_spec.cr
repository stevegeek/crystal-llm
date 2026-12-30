# ported from spec/ruby_llm/chat_file_store_sandbox_spec.rb @ ruby_llm 2.3.0
#
# Every upstream example is ported. They start real sandboxes on
# CRYSTAL_LLM_SANDBOX_BACKEND (Bubblewrap unless it names another), and are
# pending where it cannot run. ruby_llm chats on OpenAI; nothing here asks
# a model, so the chat runs on the scripted provider and calls `run_code`
# directly.
require "./spec_helper"
require "./support/chat_helpers"
require "./support/fake_sandbox"
require "file_utils"

module ChatFileStoreSandboxSpec
  CODE = %(awk -F, 'NR > 1 { sum += $2 } END { print sum }' data/orders.csv > total.txt && ) +
         %(echo changed >> data/orders.csv && cat total.txt)

  def self.tempdir(prefix : String) : String
    directory = File.tempname(prefix)
    Dir.mkdir(directory)
    File.realpath(directory)
  end

  # A chat with a file store and code execution on the configured backend,
  # its packages cached in *cache_dir*.
  def self.chat(cache_dir : String) : CrystalLLM::Chat
    ChatSpec.script
    CrystalLLM.context do |config|
      config.sandbox = CrystalLLM::MXC::Sandbox
      config.sandbox_backend = SandboxBackend.name
      config.package_cache_dir = cache_dir
    end.chat(model: "scripted-1").with_file_store.with_code_execution
  end

  def self.with_chat(& : CrystalLLM::Chat ->) : Nil
    SandboxBackend.require!
    cache_dir = tempdir("crystal_llm-packages-spec")
    begin
      yield chat(cache_dir)
    ensure
      FileUtils.rm_rf(cache_dir)
    end
  end

  def self.with_folder_chat(& : CrystalLLM::Chat, String ->) : Nil
    with_chat do |chat|
      root = tempdir("crystal_llm-store")
      begin
        chat.with_file_store(CrystalLLM::FileStore::Directory.new(root))
        yield chat, root
      ensure
        FileUtils.rm_rf(root)
      end
    end
  end

  def self.run(chat : CrystalLLM::Chat, **arguments) : Hash(String, JSON::Any)
    JSON.parse(chat.tools["run_code"].call(**arguments).as(String)).as_h
  end

  def self.store(chat : CrystalLLM::Chat) : CrystalLLM::FileStore
    chat.file_store.not_nil!
  end

  def self.attach_sales(chat : CrystalLLM::Chat) : Nil
    file = CrystalLLM::Attachment.new(IO::Memory.new("id,total\n1,10\n"), filename: "sales.csv")
    chat.add_message(role: :user, content: "Here", attachments: [file])
  end
end

private alias S = ChatFileStoreSandboxSpec

describe CrystalLLM::Chat do
  it "runs code on a copy of the files it names and saves what it writes" do
    S.with_chat do |chat|
      S.store(chat).write("data/orders.csv", "id,total\n1,10\n2,32\n")

      report = S.run(chat, language: "shell", code: S::CODE, files: ["data"])

      report["exit_code"].should eq(0)
      report["stdout"].should eq("42\n")
      report["files"].as_a.map(&.as_s).should eq(%w[data/orders.csv total.txt])
      S.store(chat).read("total.txt").should eq("42\n")
      S.store(chat).read("data/orders.csv").should end_with("changed\n")
    end
  end

  it "finds what an earlier run wrote" do
    S.with_chat do |chat|
      S.run(chat, language: "ruby", code: %(File.write("notes.txt", "from the first run")))

      report = S.run(chat, language: "ruby", code: %(print File.read("notes.txt")), files: ["notes.txt"])

      report["stdout"].should eq("from the first run")
      report.has_key?("files").should be_false
    end
  end

  it "finds the conversation's files in attachments, which it cannot change, and saves nothing from there" do
    S.with_chat do |chat|
      S.attach_sales(chat)

      report = S.run(chat, language: "shell",
        code: "cat attachments/sales.csv; echo x >> attachments/sales.csv; echo y > attachments/new.txt; true")

      report["exit_code"].should eq(0)
      report["stdout"].should eq("id,total\n1,10\n")
      report["stderr"].as_s.should match(/Read-only file system|Operation not permitted|Permission denied/)
      report.has_key?("files").should be_false
      S.store(chat).list.map(&.path).should eq(["sales.csv"])
      S.store(chat).read("sales.csv").should eq("id,total\n1,10\n")
    end
  end

  describe "with a store in a folder" do
    it "runs in the folder and changes the files in place" do
      S.with_folder_chat do |chat, root|
        written = [] of String
        chat.after_file_write { |file| written << file.path }
        S.store(chat).write("data/orders.csv", "id,total\n1,10\n2,32\n")

        report = S.run(chat, language: "shell", code: S::CODE)

        report["exit_code"].should eq(0)
        report["stdout"].should eq("42\n")
        report["files"].as_a.map(&.as_s).should eq(%w[data/orders.csv total.txt])
        File.read(File.join(root, "total.txt")).should eq("42\n")
        File.read(File.join(root, "data/orders.csv")).should end_with("changed\n")
        written.should eq(%w[data/orders.csv total.txt])
      end
    end

    it "finds an attachment at its own path" do
      S.with_folder_chat do |chat, _root|
        S.attach_sales(chat)

        report = S.run(chat, language: "shell", code: "cat sales.csv")

        report["exit_code"].should eq(0)
        report["stdout"].should eq("id,total\n1,10\n")
      end
    end

    it "reads a read-only folder linked in for the run, which it cannot change" do
      S.with_folder_chat do |chat, root|
        templates = S.tempdir("crystal_llm-templates")
        begin
          File.write(File.join(templates, "report.md"), "template")
          chat.with_code_execution(mounts: {"templates" => templates})

          report = S.run(chat, language: "shell", code: "cat templates/report.md; echo x >> templates/report.md")

          report["stdout"].should eq("template")
          File.read(File.join(templates, "report.md")).should eq("template")
          Dir.children(root).should be_empty
        ensure
          FileUtils.rm_rf(templates)
        end
      end
    end
  end
end
