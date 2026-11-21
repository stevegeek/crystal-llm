# ported from spec/ruby_llm/chat_remembered_approvals_spec.rb @ ruby_llm 2.2.3.
# ruby_llm stubs `provider.complete`; these examples script the provider
# instead. Every upstream example is ported.

require "./spec_helper"
require "./support/chat_helpers"

module ChatRememberedApprovalsSpec
  class_getter executions = [] of String

  class Refund < CrystalLLM::Tool
    requires_approval

    def self.tool_name : String
      "refund"
    end

    def execute
      ChatRememberedApprovalsSpec.executions << "refund"
      "refunded"
    end
  end

  def self.calls(*ids : String, name : String = "refund", remote : Bool = false) : CrystalLLM::Message
    tool_calls = ids.map do |id|
      CrystalLLM::ToolCall.new(id: id, name: name, arguments: {} of String => JSON::Any, remote: remote)
    end
    CrystalLLM::Message.new(role: :assistant, content: "", tool_calls: tool_calls.to_a)
  end

  def self.stubbed_chat(*responses : CrystalLLM::Message) : CrystalLLM::Chat
    ChatSpec.script(responses.to_a + [CrystalLLM::Message.new(role: :assistant, content: "All done")])
    ChatSpec.scripted_chat.with_tools(Refund)
  end
end

describe CrystalLLM::Chat do
  before_each { ChatRememberedApprovalsSpec.executions.clear }

  it "runs later calls to a tool approved with remember: true" do
    chat = ChatRememberedApprovalsSpec.stubbed_chat(ChatRememberedApprovalsSpec.calls("call_1"),
      ChatRememberedApprovalsSpec.calls("call_2"))
    chat.ask("Go")

    chat.approve(chat.pending_questions.find!(&.approval?), remember: true).complete

    ChatRememberedApprovalsSpec.executions.should eq(%w[refund refund])
  end

  it "remembers by tool call id and refuses an unknown one" do
    chat = ChatRememberedApprovalsSpec.stubbed_chat(ChatRememberedApprovalsSpec.calls("call_1"),
      ChatRememberedApprovalsSpec.calls("call_2"))
    chat.ask("Go")

    chat.approve(chat.pending_questions.find!(&.approval?).id, remember: true).complete

    ChatRememberedApprovalsSpec.executions.should eq(%w[refund refund])
    expect_raises(ArgumentError, /Unknown tool call/) { chat.approve("missing", remember: true) }
  end

  it "asks again for later calls approved without remember" do
    chat = ChatRememberedApprovalsSpec.stubbed_chat(ChatRememberedApprovalsSpec.calls("call_1"),
      ChatRememberedApprovalsSpec.calls("call_2"))
    chat.ask("Go")

    first_id = chat.pending_questions.find!(&.approval?).id
    chat.approve(first_id).complete

    ChatRememberedApprovalsSpec.executions.should eq(["refund"])
    chat.pending_questions.count(&.approval?).should eq(1)
    chat.pending_questions.find!(&.approval?).id.should_not eq(first_id)
  end

  it "remembers nothing when the approved call already has a result" do
    chat = ChatSpec.chat.with_tools(ChatRememberedApprovalsSpec::Refund)
    chat.add_message(ChatRememberedApprovalsSpec.calls("call_1"))
    chat.add_message(role: :tool, content: "refunded", tool_call_id: "call_1")
    chat.approve("call_1", remember: true)
    chat.add_message(ChatRememberedApprovalsSpec.calls("call_2"))

    chat.pending_questions.select(&.approval?).map(&.id).should eq(["call_2"])
  end

  it "remembers remote tools by name" do
    chat = ChatSpec.chat
    chat.add_message(ChatRememberedApprovalsSpec.calls("call_1", name: "deploy", remote: true))
    chat.approve("call_1", remember: true)
    chat.add_message(ChatRememberedApprovalsSpec.calls("call_2", name: "deploy", remote: true))

    chat.pending_questions.select(&.approval?).should be_empty
  end
end
