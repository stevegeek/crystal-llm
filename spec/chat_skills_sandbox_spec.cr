# ported from spec/ruby_llm/chat_skills_sandbox_spec.rb @ ruby_llm 2.3.0
#
# These start real sandboxes on CRYSTAL_LLM_SANDBOX_BACKEND (Bubblewrap
# unless it names another), and are pending where it cannot run. The chat
# runs on the scripted provider where ruby_llm stubs `provider.complete`.
require "./spec_helper"
require "./support/chat_helpers"
require "./support/fake_sandbox"
require "file_utils"

module ChatSkillsSandboxSpec
  FIXTURES = File.expand_path("fixtures/skills", __DIR__)

  def self.with_chat(& : CrystalLLM::Chat ->) : Nil
    SandboxBackend.require!
    cache_dir = File.tempname("crystal_llm-packages-spec")
    Dir.mkdir(cache_dir)
    CrystalLLM::Skill.roots << FIXTURES
    begin
      ChatSpec.script
      yield CrystalLLM.context { |config|
        config.sandbox = CrystalLLM::MXC::Sandbox
        config.sandbox_backend = SandboxBackend.name
        config.package_cache_dir = cache_dir
      }.chat(model: "scripted-1")
    ensure
      CrystalLLM::Skill.roots = nil
      FileUtils.rm_rf(cache_dir)
    end
  end

  def self.calling(id : String, name : String, arguments : Hash(String, String)) : CrystalLLM::Message
    ChatSpec.tool_call_message({id, name, arguments.transform_values { |value| JSON::Any.new(value) }})
  end
end

describe CrystalLLM::Chat do
  it "runs a skill's script in the sandbox and returns the file it writes" do
    ChatSkillsSandboxSpec.with_chat do |chat|
      code = chat.with_code_execution(languages: %w[shell python]).tools["run_code"].as(CrystalLLM::CodeExecution)
      pending!("python3 is not available in the sandbox") unless code.languages.includes?("python")

      chat.with_skills.with_code_execution
      command = "ls skills && python3 skills/csv-report/scripts/report.py attachments/sample.csv report.md"
      ChatSpec.script(
        ChatSkillsSandboxSpec.calling("call_1", "load_skill", {"skill" => "csv-report"}),
        ChatSkillsSandboxSpec.calling("call_2", "run_code", {"language" => "shell", "code" => command}),
        CrystalLLM::Message.new(role: :assistant, content: "Here is the report."))

      chat.ask("Write a report on this CSV", with: File.expand_path("fixtures/sample.csv", __DIR__))
      instructions, run = chat.messages.select(&.tool_result?)
      report = JSON.parse(run.content.to_s)

      instructions.content.to_s.should contain("python3 skills/csv-report/scripts/report.py")
      report["exit_code"].should eq(0)
      report["stdout"].should eq("csv-report\nticket-codes\n")
      report["files"].should eq(JSON.parse(%(["report.md"])))
      run.attachments.map(&.filename).should eq(["report.md"])
      run.attachments.first.content.should eq("# Report\n\nRows: 2\nColumns: invoice, amount, due\n")
    end
  end

  it "keeps skill folders read-only" do
    ChatSkillsSandboxSpec.with_chat do |chat|
      chat.with_skills(:csv_report).with_code_execution
      result = chat.tools["run_code"].call(language: "shell", code: "touch skills/csv-report/new.txt")

      JSON.parse(result.as(String))["exit_code"].should_not eq(0)
      File.exists?(File.join(ChatSkillsSandboxSpec::FIXTURES, "csv-report/new.txt")).should be_false
    end
  end
end
