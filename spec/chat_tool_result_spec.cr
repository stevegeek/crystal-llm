# ported from spec/ruby_llm/chat_tool_result_spec.rb @ ruby_llm 2.3.0. ruby_llm
# stubs `provider.complete`; this example scripts the provider instead.
# Every upstream example is ported.

require "./spec_helper"
require "./support/chat_helpers"

module ChatToolResultSpec
  class_property runs = [] of String

  class Mixed < CrystalLLM::Tool
    description "Returns a result the chat cannot send"

    def self.tool_name : String
      "mixed"
    end

    def execute
      ChatToolResultSpec.runs << "run"
      [CrystalLLM::Attachment.new(IO::Memory.new("x"), filename: "x.txt"), 42]
    end
  end
end

describe CrystalLLM::Chat do
  it "sends a result it cannot split back as an error and does not run the tool again" do
    ChatToolResultSpec.runs.clear
    calls = ChatSpec.script(
      CrystalLLM::Message.new(role: :assistant, content: "", tool_calls: [
        CrystalLLM::ToolCall.new(id: "call_1", provider_call_id: "call_1", name: "mixed"),
      ]),
      CrystalLLM::Message.new(role: :assistant, content: "Done"))
    chat = ChatSpec.scripted_chat.with_tools(ChatToolResultSpec::Mixed)

    chat.ask("Go").content.should eq("Done")

    result = chat.messages.find!(&.tool_result?)
    JSON.parse(result.content.not_nil!)["error"].as_s.should contain("Strings and CrystalLLM::Attachments")
    ChatToolResultSpec.runs.size.should eq(1)
    calls.last.messages.map(&.role).should eq(%w[user assistant tool])
  end
end
