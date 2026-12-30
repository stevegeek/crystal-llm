# ported from spec/ruby_llm/chat_skills_spec.rb @ ruby_llm 2.3.0.
# ruby_llm chats on OpenAI and stubs `provider.complete`; here chats run on
# the scripted provider (`ChatSpec.script`), in a context whose sandbox is
# a FakeSandbox, and the messages a request sent are the scripted
# provider's record of the call. `load_skill` results are ToolResults: the
# text as a String, an error as a JSON object.
# The live "following a skill" example runs against a scripted model.

require "./spec_helper"
require "file_utils"
require "./support/code_execution_helpers"

module ChatSkillsSpec
  FIXTURES = File.expand_path("fixtures/skills", __DIR__)

  def self.context(sandbox : FakeSandbox = FakeSandbox.new) : CrystalLLM::Context
    ChatSpec.script
    CodeExecutionSpec.context(sandbox)
  end

  def self.chat(sandbox : FakeSandbox = FakeSandbox.new) : CrystalLLM::Chat
    context(sandbox).chat(model: "scripted-1")
  end

  def self.load_skill(chat : CrystalLLM::Chat, skill : String, file : String? = nil) : CrystalLLM::ToolResult
    tool = chat.tools["load_skill"]
    file ? tool.call(skill: skill, file: file) : tool.call(skill: skill)
  end

  def self.error(message : String) : JSON::Any
    JSON::Any.new({"error" => JSON::Any.new(message)})
  end

  def self.error_of(result : CrystalLLM::ToolResult) : String?
    result.as?(JSON::Any).try(&.as_h?).try(&.["error"]?).try(&.as_s)
  end

  def self.sent_messages(chat : CrystalLLM::Chat) : Array(CrystalLLM::Message)
    calls = ChatSpec.script(CrystalLLM::Message.new(role: :assistant, content: "Done"))
    chat.ask("Hello")
    calls.last.messages
  end
end

describe CrystalLLM::Chat do
  before_each { CrystalLLM::Skill.roots << ChatSkillsSpec::FIXTURES }
  after_each { CrystalLLM::Skill.roots = nil }

  describe "#with_skills" do
    it "adds every skill under the skill roots when called bare or with true" do
      context = ChatSkillsSpec.context
      chat = context.chat(model: "scripted-1")

      chat.skills.should eq([] of CrystalLLM::Skill)
      chat.with_skills.should be(chat)
      chat.skills.map(&.name).should eq(%w[csv-report ticket-codes])
      context.chat(model: "scripted-1").with_skills(true).skills.map(&.name).should eq(%w[csv-report ticket-codes])
    end

    it "adds skills by name and by path, and removes them with false" do
      chat = ChatSkillsSpec.chat
      chat.with_skills(:ticket_codes, File.join(ChatSkillsSpec::FIXTURES, "csv-report"))

      chat.skills.map(&.name).should eq(%w[ticket-codes csv-report])
      chat.with_skills(false).skills.should eq([] of CrystalLLM::Skill)
    end

    it "adds to the skills it has, once each" do
      chat = ChatSkillsSpec.chat
      chat.with_skills(:ticket_codes).with_skills(:csv_report, Path.new(ChatSkillsSpec::FIXTURES).join("ticket-codes"))

      chat.skills.map(&.name).should eq(%w[ticket-codes csv-report])
    end

    it "rejects nil, true or false with names, and two skills of one name" do
      chat = ChatSkillsSpec.chat
      other = File.join(Dir.tempdir, "crystal_llm-skills-#{Random::Secure.hex(8)}")
      begin
        Dir.mkdir_p(File.join(other, "ticket-codes"))
        File.write(File.join(other, "ticket-codes/SKILL.md"), "---\nname: ticket-codes\ndescription: Copy.\n---\n")

        expect_raises(ArgumentError, /cannot be nil/) { chat.with_skills(nil) }
        expect_raises(ArgumentError, /take no skill names/) { chat.with_skills(true, :csv_report) }
        expect_raises(ArgumentError, /Two skills are named ticket-codes/) do
          chat.with_skills(:ticket_codes, File.join(other, "ticket-codes"))
        end
        expect_raises(ArgumentError, /Symbols, paths/) { chat.with_skills(42) }
      ensure
        FileUtils.rm_rf(other)
      end
    end

    it "raises for a missing skill when configured" do
      chat = ChatSkillsSpec.chat

      expect_raises(CrystalLLM::SkillNotFoundError) { chat.with_skills(:missing) }
    end

    it "gives the model the load_skill tool only while it has skills" do
      chat = ChatSkillsSpec.chat
      chat.tools.has_key?("load_skill").should be_false

      tool = chat.with_skills(:ticket_codes).tools["load_skill"]

      tool.parameters_schema.not_nil!["required"].should eq(JSON::Any.new([JSON::Any.new("skill")]))
      chat.with_skills(false).tools.has_key?("load_skill").should be_false
    end
  end

  describe "the skill listing" do
    it "lists every skill in a system message of each request, after the instructions" do
      chat = ChatSkillsSpec.chat
      chat.with_instructions("Be terse.").with_skills

      sent = ChatSkillsSpec.sent_messages(chat)

      sent.map(&.role).should eq(%w[system system user])
      sent.first.content.should eq("Be terse.")
      sent[1].content.to_s.should contain("call load_skill")
      sent[1].content.to_s.should contain(
        "<skills>\n- csv-report: Summarizes a CSV file into a Markdown report. Use when someone asks for a report " \
        "on a CSV file.\n- ticket-codes: Builds the official code for a support ticket number. Use whenever " \
        "someone asks for a ticket code.\n</skills>"
      )
    end

    it "is rendered for each request and never stored in the messages" do
      chat = ChatSkillsSpec.chat
      chat.with_skills(:ticket_codes)
      ChatSkillsSpec.sent_messages(chat)

      chat.messages.map(&.role).should eq(%w[user assistant])
      chat.render.to_s.should contain("ticket-codes: Builds the official code")
      chat.with_skills(false).render.to_s.should_not contain("load_skill")
    end

    it "says skill scripts cannot run without code execution" do
      chat = ChatSkillsSpec.chat
      listing = ChatSkillsSpec.sent_messages(chat.with_skills(:ticket_codes)).first.content.to_s

      listing.should contain("This conversation cannot run code, so skill scripts cannot run.")
    end

    it "says where skill scripts run with code execution" do
      chat = ChatSkillsSpec.chat
      listing = ChatSkillsSpec.sent_messages(chat.with_skills(:csv_report).with_code_execution).first.content.to_s

      listing.should contain("mounted read-only in every run_code working directory at skills/<name>/")
    end
  end

  describe "the load_skill tool" do
    it "returns the instructions without the front matter" do
      chat = ChatSkillsSpec.chat
      result = ChatSkillsSpec.load_skill(chat.with_skills(:ticket_codes), "ticket-codes").as(String)

      result.should start_with("# Skill: ticket-codes\n\n")
      result.should contain("cannot run code")
      result.should contain("# Ticket codes\n\n1. Read references/FORMAT.md")
      result.should_not contain("license: MIT")
      ChatSkillsSpec.load_skill(chat, "ticket-codes", "SKILL.md").should eq(result)
    end

    it "says where the skill folder is with code execution" do
      chat = ChatSkillsSpec.chat
      result = ChatSkillsSpec.load_skill(chat.with_skills(:csv_report).with_code_execution, "csv-report").as(String)

      result.should contain("Its folder is at skills/csv-report/ in run_code's working directory, read-only")
    end

    it "returns a file inside the skill folder" do
      chat = ChatSkillsSpec.chat
      chat.with_skills(:ticket_codes)

      ChatSkillsSpec.load_skill(chat, "ticket-codes", "references/FORMAT.md")
        .should eq(File.read(File.join(ChatSkillsSpec::FIXTURES, "ticket-codes/references/FORMAT.md")))
      ChatSkillsSpec.load_skill(chat, "ticket-codes", "skills/ticket-codes/references/FORMAT.md").as(String)
        .should contain("TKT-21-ZX")
    end

    it "refuses files outside the skill folder, missing files, and unknown skills" do
      chat = ChatSkillsSpec.chat
      chat.with_skills(:ticket_codes, :csv_report)

      ChatSkillsSpec.load_skill(chat, "ticket-codes", "../csv-report/SKILL.md")
        .should eq(ChatSkillsSpec.error("../csv-report/SKILL.md is not a path inside the ticket-codes skill"))
      ChatSkillsSpec.error_of(ChatSkillsSpec.load_skill(chat, "ticket-codes", "/etc/hosts")).should_not be_nil
      ChatSkillsSpec.load_skill(chat, "ticket-codes", "missing.md")
        .should eq(ChatSkillsSpec.error("The ticket-codes skill has no file missing.md"))
      ChatSkillsSpec.load_skill(chat, "nope")
        .should eq(ChatSkillsSpec.error("No skill named nope. Skills: ticket-codes, csv-report"))
    end

    it "lists a folder and refuses binary and large files" do
      chat = ChatSkillsSpec.chat
      folder = File.join(Dir.tempdir, "crystal_llm-skills-#{Random::Secure.hex(8)}")
      begin
        skill = File.join(folder, "assets-demo")
        Dir.mkdir_p(File.join(skill, "assets/icons"))
        File.write(File.join(skill, "SKILL.md"), "---\nname: assets-demo\ndescription: Has assets.\n---\nBody\n")
        FileUtils.cp(File.expand_path("fixtures/ruby.png", __DIR__), File.join(skill, "assets/logo.png"))
        File.write(File.join(skill, "assets/big.txt"), "a" * (CrystalLLM::Skill::Loader::MAX_FILE_SIZE + 1))
        chat.with_skills(skill)

        ChatSkillsSpec.load_skill(chat, "assets-demo", "assets")
          .should eq(ChatSkillsSpec.error("assets is a folder holding: big.txt, icons/, logo.png"))
        ChatSkillsSpec.error_of(ChatSkillsSpec.load_skill(chat, "assets-demo", "assets/logo.png"))
          .should eq("assets/logo.png is not a text file. This conversation cannot run code to use it.")
        ChatSkillsSpec.error_of(ChatSkillsSpec.load_skill(chat.with_code_execution, "assets-demo", "assets/big.txt"))
          .not_nil!.should end_with("Use it from run_code at skills/assets-demo/assets/big.txt.")
      ensure
        FileUtils.rm_rf(folder)
      end
    end
  end

  describe "code execution" do
    it "mounts every skill folder read-only at skills/<name>/ in each run" do
      seen = nil.as(Hash(String, String)?)
      sandbox = FakeSandbox.new(handler: ->(run : FakeSandbox::Run) do
        seen = %w[csv-report ticket-codes].to_h do |name|
          {name, File.realpath(File.join(run.directory.not_nil!, "skills", name))}
        end
        FakeSandbox.result(stdout: "ok").as(CrystalLLM::Sandbox::Result)
      end)
      chat = ChatSkillsSpec.chat(sandbox)
      chat.with_code_execution.with_skills(:csv_report, :ticket_codes)

      chat.tools["run_code"].call(language: "shell", code: "ls skills")
      run = sandbox.code_runs.last

      seen.should eq({"csv-report"   => File.join(ChatSkillsSpec::FIXTURES, "csv-report"),
                      "ticket-codes" => File.join(ChatSkillsSpec::FIXTURES, "ticket-codes")})
      run.readable.should contain(File.join(ChatSkillsSpec::FIXTURES, "csv-report"))
      run.readable.should contain(File.join(ChatSkillsSpec::FIXTURES, "ticket-codes"))
      run.writable.should_not contain(File.join(ChatSkillsSpec::FIXTURES, "csv-report"))
    end
  end

  describe "following a skill" do
    it "loads a skill and its reference file and follows them" do
      chat = ChatSkillsSpec.chat.with_skills
      load = ->(id : String, file : String?) do
        arguments = {"skill" => JSON::Any.new("ticket-codes")}
        arguments["file"] = JSON::Any.new(file) if file
        ChatSpec.tool_call_message({id, "load_skill", arguments})
      end
      calls = ChatSpec.script(load.call("call_1", nil), load.call("call_2", "references/FORMAT.md"),
        ChatSpec.answer("TKT-42-ZX"))

      chat.ask("What is the ticket code for ticket 6?").content.should eq("TKT-42-ZX")

      results = chat.messages.select(&.tool_result?).map(&.content.to_s)
      results[0].should contain("Read references/FORMAT.md")
      results[1].should contain("TKT-21-ZX")
      calls.all? { |call| call.messages.any?(&.content.to_s.includes?("<skills>")) }.should be_true
      chat.messages.none?(&.content.to_s.includes?("<skills>")).should be_true
    end
  end
end
