# ported from spec/ruby_llm/chat_native_shell_live_spec.rb @ ruby_llm 2.3.0
#
# Every upstream example is live; here each runs against a local server that
# answers with the responses upstream recorded for it (see `RecordedChat`).

require "./spec_helper"
require "./support/recorded_chat"

module ChatNativeShellLiveSpec
  # Answers in place of the sandbox, with the report the code execution tool
  # writes, so the recording does not depend on the machine.
  class ShellRunner < CrystalLLM::Tool
    description "Runs code"
    parameter :code
    parameter :language

    def self.tool_name : String
      CrystalLLM::CodeExecution.tool_name
    end

    def execute(code : String, language : String)
      {exit_code: 0, stdout: "notes.txt\nreport.pdf\n", stderr: "", language: language, code: code}.to_json
    end
  end

  def self.last_body(requests : Array(TransportSpec::Request)) : JSON::Any
    JSON.parse(requests.last.body)
  end
end

describe CrystalLLM::Chat do
  it "runs an OpenAI local shell call and returns its output" do
    RecordedChat.with_provider("openai", "chat_runs_an_openai_local_shell_call_and_returns_its_output") do |requests|
      chat = CrystalLLM.chat(model: "gpt-6.2-sol", provider: :openai)
        .with_provider_tools(JSON.parse(%({"type": "shell", "environment": {"type": "local"}})).as_h)
        .with_tools(ChatNativeShellLiveSpec::ShellRunner)

      response = chat.ask("Use the shell to list the files in the current directory, then tell me their names.")

      call = chat.messages.find!(&.tool_call?).tool_calls.values.first
      call.name.should eq("run_code")
      call.remote?.should be_false
      call.arguments["language"].should eq("shell")
      output = ChatNativeShellLiveSpec.last_body(requests)["input"].as_a
        .find! { |item| item["type"]? == "shell_call_output" }
      output["output"][0]["outcome"].should eq(JSON.parse(%({"type": "exit", "exit_code": 0})))
      response.content.to_s.should contain("report.pdf")
    end
  end

  it "runs an Anthropic bash call and returns its output" do
    RecordedChat.with_provider("anthropic", "chat_runs_an_anthropic_bash_call_and_returns_its_output") do |requests|
      chat = CrystalLLM.chat(model: "claude-sonnet-5", provider: :anthropic)
        .with_provider_tools(JSON.parse(%({"type": "bash_20250124", "name": "bash"})).as_h)
        .with_tools(ChatNativeShellLiveSpec::ShellRunner)

      response = chat.ask("Use bash to list the files in the current directory, then tell me their names.")

      call = chat.messages.find!(&.tool_call?).tool_calls.values.first
      call.name.should eq("run_code")
      call.remote?.should be_false
      replayed = ChatNativeShellLiveSpec.last_body(requests)["messages"].as_a.flat_map(&.["content"].as_a)
      replayed.any? { |block| block["type"] == "tool_use" && block["name"] == "bash" }.should be_true
      response.content.to_s.should contain("report.pdf")
    end
  end
end
