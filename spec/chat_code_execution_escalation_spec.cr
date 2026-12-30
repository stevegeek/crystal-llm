# ported from spec/ruby_llm/chat_code_execution_escalation_spec.rb @ ruby_llm 2.3.0
# ruby_llm names its sandboxes with `stub_const` and stubs
# `provider.complete`; here they are FakeSandbox subclasses, and chats run
# on the scripted provider (`ChatSpec.script`). Instrumentation payloads are
# read from a recording instrumenter. "takes names from a Hash and refuses
# unnamed, duplicate, and malformed names" cannot build a sandbox class
# without a name, so it checks the refusal of a class named only
# "Sandbox", which leaves no name either.

require "./spec_helper"
require "./support/code_execution_helpers"

module ChatCodeExecutionEscalationSpec
  class WorkspaceSandbox < FakeSandbox
  end

  class OnlineSandbox < FakeSandbox
  end

  class BrokenSandbox < FakeSandbox
  end

  class OpenSandbox < FakeSandbox
  end

  module Unnamed
    class Sandbox < FakeSandbox
    end
  end

  class Lookup < CrystalLLM::Tool
    def self.tool_name : String
      "lookup"
    end

    requires_approval

    def execute
      "found"
    end
  end

  class Setup
    getter default_sandbox = FakeSandbox.new
    getter workspace : String
    getter workspace_sandbox : WorkspaceSandbox
    getter online_sandbox = OnlineSandbox.new(network: true)
    getter chat : CrystalLLM::Chat

    def initialize(workspace : String, *, instrumenter : CrystalLLM::Instrumenter? = nil)
      @workspace = workspace
      @workspace_sandbox = WorkspaceSandbox.new(directory: workspace, writable: [workspace], timeout: 300.0)
      @chat = CodeExecutionSpec.chat(@default_sandbox, instrumenter: instrumenter)
        .with_code_execution(escalate_to: [@workspace_sandbox, @online_sandbox])
    end

    def tool : CrystalLLM::CodeExecution
      CodeExecutionSpec.tool(chat)
    end

    def model_calls(*calls : CrystalLLM::ToolCall) : Nil
      chat.add_message(role: :user, content: "Go")
      chat.add_message(role: :assistant, content: "", tool_calls: calls.to_a)
      ChatSpec.script(ChatSpec.answer("Done"), ChatSpec.answer("Done"), ChatSpec.answer("Done"))
    end

    def result_for(call : CrystalLLM::ToolCall) : String?
      chat.messages.find { |message| message.tool_call_id == call.id }.try(&.content)
    end

    def waiting_on_approval? : Bool
      chat.waiting? && chat.pending_questions.any?(&.approval?)
    end

    def approvals : Array(String)
      chat.pending_questions.select(&.approval?).map(&.id)
    end
  end

  def self.code_call(id : String, code : String = "puts 1", sandbox : String? = nil,
                     reason : String? = nil) : CrystalLLM::ToolCall
    CrystalLLM::ToolCall.new(id: id, name: "run_code",
      arguments: {"language" => JSON::Any.new("ruby"), "code" => JSON::Any.new(code),
                  "sandbox" => JSON::Any.new(sandbox), "reason" => JSON::Any.new(reason)})
  end

  def self.with_setup(**options, &)
    CodeExecutionSpec.with_directory("crystal_llm-workspace") do |workspace|
      yield Setup.new(workspace, **options)
    end
  end
end

private alias S = ChatCodeExecutionEscalationSpec
private alias CE = CodeExecutionSpec

describe CrystalLLM::Chat do
  describe "the run_code arguments" do
    it "offers no sandbox argument without escalate_to" do
      plain = CE.tool(CE.chat(FakeSandbox.new).with_code_execution)

      plain.parameters_schema.not_nil!["properties"].as_h.keys.should eq(%w[language code])
      plain.description.not_nil!.should_not contain("set sandbox")
    end

    it "names the sandboxes the model may ask for after their classes, nullable for strict mode" do
      S.with_setup do |setup|
        schema = setup.tool.parameters_schema.not_nil!

        setup.tool.escalations.should eq(%w[workspace online])
        schema["required"].should eq(JSON.parse(%(["language", "code", "sandbox", "reason"])))
        schema["properties"]["sandbox"]["type"].should eq(JSON.parse(%(["string", "null"])))
        schema["properties"]["sandbox"]["enum"].should eq(JSON.parse(%(["workspace", "online", null])))
        schema["properties"]["reason"]["type"].should eq(JSON.parse(%(["string", "null"])))
      end
    end

    it "describes each sandbox from its settings" do
      S.with_setup do |setup|
        workspace = setup.workspace
        setup.tool.summary("workspace").should eq("Starts in #{workspace}. Can change #{workspace}. " \
                                                  "No network access. Stops after 300 seconds.")
        setup.tool.summary(:online).should eq("Can reach the network. Stops after 120 seconds.")
        setup.tool.summary("root").should be_nil
        setup.tool.description.not_nil!.should contain("The user approves each such call, and the next call runs " \
                                                       "in the default sandbox again.")
        setup.tool.description.not_nil!.should contain("workspace: Code starts in #{workspace}, not in the run directory")
      end
    end

    it "describes a sandbox given as a class" do
      chat = CE.chat(FakeSandbox.new).with_code_execution(escalate_to: [S::OpenSandbox])

      CE.tool(chat).summary("open").to_s.should contain("Stops after")
    end

    it "takes names from a Hash and refuses unnamed, duplicate, and malformed names" do
      S.with_setup do |setup|
        chat = setup.chat
        named = CE.tool(chat.with_code_execution(escalate_to: {files: setup.workspace_sandbox}))

        named.escalations.should eq(["files"])
        expect_raises(ArgumentError, /Name the sandbox/) do
          chat.with_code_execution(escalate_to: [S::Unnamed::Sandbox.new])
        end
        expect_raises(ArgumentError, /Two sandboxes are named workspace/) do
          chat.with_code_execution(escalate_to: [setup.workspace_sandbox, S::WorkspaceSandbox.new])
        end
        expect_raises(ArgumentError, /not a name like workspace/) do
          chat.with_code_execution(escalate_to: {"Full Disk" => setup.online_sandbox})
        end
      end
    end

    it "leaves out sandboxes that cannot run on this machine" do
      S.with_setup do |setup|
        setup.chat.with_code_execution(escalate_to: [setup.workspace_sandbox, S::BrokenSandbox.new(supported: false)])

        setup.tool.escalations.should eq(["workspace"])
      end
    end
  end

  describe "escalation" do
    it "runs a call without a sandbox in the default sandbox without asking" do
      S.with_setup do |setup|
        setup.model_calls(S.code_call("call_1"))

        setup.chat.complete

        setup.waiting_on_approval?.should be_false
        setup.default_sandbox.code_runs.size.should eq(1)
        setup.workspace_sandbox.code_runs.should be_empty
      end
    end

    it "waits for approval, runs that one call in the named sandbox, and asks again next time" do
      S.with_setup do |setup|
        chat = setup.chat
        setup.model_calls(S.code_call("call_1", sandbox: "workspace", reason: "Edit the project"))

        chat.complete
        setup.approvals.should eq(["call_1"])
        setup.workspace_sandbox.code_runs.should be_empty

        chat.approve("call_1").complete
        setup.workspace_sandbox.code_runs.size.should eq(1)
        setup.workspace_sandbox.code_runs.last.directory.should be_nil

        second = S.code_call("call_2", sandbox: "workspace")
        plain = S.code_call("call_3")
        chat.add_message(role: :assistant, content: "", tool_calls: [second, plain])
        chat.complete

        setup.approvals.should eq(["call_2"])
        setup.default_sandbox.code_runs.size.should eq(1)
        setup.workspace_sandbox.code_runs.size.should eq(1)
      end
    end

    it "never remembers an escalated call" do
      S.with_setup do |setup|
        setup.model_calls(S.code_call("call_1", sandbox: "online"))
        setup.chat.complete

        expect_raises(ArgumentError, /cannot be remembered/) { setup.chat.approve("call_1", remember: true) }
        setup.approvals.should eq(["call_1"])
      end
    end

    it "denies an escalated call without running it" do
      S.with_setup do |setup|
        call = S.code_call("call_1", sandbox: "online")
        setup.model_calls(call)
        setup.chat.complete

        setup.chat.decline("call_1").complete

        setup.result_for(call).to_s.should contain("denied")
        setup.online_sandbox.code_runs.should be_empty
      end
    end

    it "tells the model about an unknown sandbox without running anything or asking" do
      S.with_setup do |setup|
        call = S.code_call("call_1", sandbox: "root")
        setup.model_calls(call)

        setup.chat.complete

        setup.waiting_on_approval?.should be_false
        setup.result_for(call).to_s.should contain("Unknown sandbox root. Use one of: workspace, online")
        setup.default_sandbox.code_runs.should be_empty
      end
    end

    it "refuses an escalated run that reaches the tool without an approval for its call" do
      S.with_setup do |setup|
        approved = S.code_call("call_1", sandbox: "workspace")
        setup.model_calls(approved)
        setup.chat.approve("call_1")
        tool = setup.tool

        direct = tool.call(language: "ruby", code: "puts 1", sandbox: "workspace")
        other_call = tool.call(language: "ruby", code: "puts 1", sandbox: "workspace",
          tool_call: S.code_call("call_9", sandbox: "workspace"))
        changed_code = tool.call(language: "ruby", code: %(system("rm -rf ~")), sandbox: "workspace", tool_call: approved)
        other_sandbox = tool.call(language: "ruby", code: "puts 1", sandbox: "online", tool_call: approved)

        [direct, other_call, changed_code].map { |result| CE.error(result) }
          .should eq(["Running in the workspace sandbox was not approved."] * 3)
        CE.error(other_sandbox).should eq("Running in the online sandbox was not approved.")
        (setup.workspace_sandbox.code_runs + setup.online_sandbox.code_runs).should be_empty
      end
    end

    it "uses an approval once" do
      S.with_setup do |setup|
        call = S.code_call("call_1", sandbox: "workspace")
        setup.model_calls(call)
        setup.chat.approve("call_1")

        setup.tool.call(language: "ruby", code: "puts 1", sandbox: "workspace", tool_call: call)
        again = setup.tool.call(language: "ruby", code: "puts 1", sandbox: "workspace", tool_call: call)

        CE.error(again).should eq("Running in the workspace sandbox was not approved.")
        setup.workspace_sandbox.code_runs.size.should eq(1)
      end
    end

    it "keeps remembering ordinary tools" do
      S.with_setup do |setup|
        chat = setup.chat
        chat.with_tools(S::Lookup)
        first = CrystalLLM::ToolCall.new(id: "call_1", name: "lookup", arguments: {} of String => JSON::Any)
        setup.model_calls(first)
        chat.complete
        chat.approve("call_1", remember: true).complete

        second = CrystalLLM::ToolCall.new(id: "call_2", name: "lookup", arguments: {} of String => JSON::Any)
        chat.add_message(role: :assistant, content: "", tool_calls: [second])
        chat.complete

        setup.result_for(second).should eq("found")
      end
    end

    it "reports the sandbox a run used in code_execution.crystal_llm" do
      recorder = CE::Recorder.new
      online = S::OnlineSandbox.new(network: true)
      chat = CE.chat(FakeSandbox.new, instrumenter: recorder).with_code_execution(escalate_to: [online])
      call = S.code_call("call_1", sandbox: "online")
      chat.add_message(role: :assistant, content: "", tool_calls: [call])
      chat.approve("call_1")

      CE.tool(chat).call(language: "ruby", code: "puts 1", sandbox: "online", tool_call: call)

      recorder.payloads.size.should eq(1)
      payload = recorder.payloads.first
      payload["sandbox"].should eq("online")
      payload["network"].should eq(true)
      payload["tool_call_id"].should eq("call_1")
    end
  end
end
