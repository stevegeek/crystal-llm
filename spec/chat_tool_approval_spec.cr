# ported from spec/ruby_llm/chat_tool_approval_spec.rb @ ruby_llm 2.3.0. ruby_llm
# stubs `provider.complete`; these examples script the provider instead.
# Every upstream example is ported.

require "./spec_helper"
require "./support/chat_helpers"

module ChatToolApprovalSpec
  class_getter executions = [] of String
  class_getter resolver_calls = [] of String

  class Dangerous < CrystalLLM::Tool
    requires_approval

    def self.tool_name : String
      "dangerous"
    end

    def execute
      ChatToolApprovalSpec.executions << "dangerous"
      "done"
    end
  end

  class Harmless < CrystalLLM::Tool
    def self.tool_name : String
      "harmless"
    end

    def execute
      ChatToolApprovalSpec.executions << "harmless"
      "fine"
    end
  end

  class Approving < Dangerous
    requires_approval { |_tool_call| true }
  end

  class Denying < Dangerous
    requires_approval { |_tool_call| false }
  end

  class Lazy < Dangerous
    requires_approval do |tool_call|
      ChatToolApprovalSpec.resolver_calls << tool_call.id.to_s
      nil
    end
  end

  def self.tool_call_message(calls : Hash(String, String)) : CrystalLLM::Message
    tool_calls = calls.map { |id, name| CrystalLLM::ToolCall.new(id: id, name: name, arguments: {} of String => JSON::Any) }
    CrystalLLM::Message.new(role: :assistant, content: "", tool_calls: tool_calls)
  end

  def self.final_message : CrystalLLM::Message
    CrystalLLM::Message.new(role: :assistant, content: "All done")
  end

  def self.stubbed_chat(*responses : CrystalLLM::Message, tools : Tuple) : CrystalLLM::Chat
    ChatSpec.script(responses.to_a)
    ChatSpec.scripted_chat.with_tools(*tools)
  end
end

describe CrystalLLM::Chat do
  before_each do
    ChatToolApprovalSpec.executions.clear
    ChatToolApprovalSpec.resolver_calls.clear
  end

  it "parks the loop until a decision is recorded" do
    chat = ChatToolApprovalSpec.stubbed_chat(ChatToolApprovalSpec.tool_call_message({"call_1" => "dangerous"}),
      ChatToolApprovalSpec.final_message, tools: {ChatToolApprovalSpec::Dangerous})

    response = chat.ask("Do the thing")

    (chat.waiting? && chat.pending_questions.any?(&.approval?)).should be_true
    chat.complete?.should be_false
    ChatToolApprovalSpec.executions.should be_empty
    response.tool_calls.keys.should eq(chat.pending_questions.select(&.approval?).map(&.id))
  end

  it "resumes and executes after approve" do
    chat = ChatToolApprovalSpec.stubbed_chat(ChatToolApprovalSpec.tool_call_message({"call_1" => "dangerous"}),
      ChatToolApprovalSpec.final_message, tools: {ChatToolApprovalSpec::Dangerous})
    chat.ask("Do the thing")

    chat.approve(chat.pending_questions.find!(&.approval?).id)
    response = chat.complete

    ChatToolApprovalSpec.executions.should eq(["dangerous"])
    response.try(&.content).should eq("All done")
    chat.complete?.should be_true
    (chat.waiting? && chat.pending_questions.any?(&.approval?)).should be_false
  end

  it "marks an approval accepted when the question or the chat approves it" do
    approved = [true, false].map do |by_question|
      chat = ChatToolApprovalSpec.stubbed_chat(ChatToolApprovalSpec.tool_call_message({"call_1" => "dangerous"}),
        ChatToolApprovalSpec.final_message, tools: {ChatToolApprovalSpec::Dangerous})
      chat.ask("Do the thing")
      question = chat.pending_questions.find!(&.approval?)

      by_question ? question.approve : chat.approve(question)
      question
    end

    approved.all?(&.answered?).should be_true
    approved.map(&.response).should eq([CrystalLLM::Question::ACCEPTED, CrystalLLM::Question::ACCEPTED])
  end

  it "leaves an approval unanswered when its call already has a result" do
    chat = ChatToolApprovalSpec.stubbed_chat(ChatToolApprovalSpec.tool_call_message({"call_1" => "dangerous"}),
      ChatToolApprovalSpec.final_message, tools: {ChatToolApprovalSpec::Dangerous})
    chat.ask("Do the thing")
    question = chat.pending_questions.find!(&.approval?)
    chat.add_message(role: :tool, content: "done", tool_call_id: "call_1")

    chat.approve(question)

    question.answered?.should be_false
  end

  it "closes the calls that wait for a decision when the chat is cancelled" do
    chat = ChatToolApprovalSpec.stubbed_chat(ChatToolApprovalSpec.tool_call_message({"call_1" => "dangerous"}),
      ChatToolApprovalSpec.final_message, tools: {ChatToolApprovalSpec::Dangerous})
    chat.ask("Do the thing")
    chat.cancel

    expect_raises(CrystalLLM::CancelledError) { chat.complete }
    chat.waiting?.should be_false
    chat.cancelled?.should be_false
    chat.messages.last.cancelled?.should be_true
    chat.ask("Never mind").content.should eq("All done")
    ChatToolApprovalSpec.executions.should be_empty
  end

  it "accepts a ToolCall for approve" do
    chat = ChatToolApprovalSpec.stubbed_chat(ChatToolApprovalSpec.tool_call_message({"call_1" => "dangerous"}),
      ChatToolApprovalSpec.final_message, tools: {ChatToolApprovalSpec::Dangerous})
    response = chat.ask("Do the thing")

    chat.approve(response.tool_calls.values.first)
    chat.complete

    ChatToolApprovalSpec.executions.should eq(["dangerous"])
  end

  it "appends a structured denial result after deny" do
    chat = ChatToolApprovalSpec.stubbed_chat(ChatToolApprovalSpec.tool_call_message({"call_1" => "dangerous"}),
      ChatToolApprovalSpec.final_message, tools: {ChatToolApprovalSpec::Dangerous})
    chat.ask("Do the thing")

    id = chat.pending_questions.find!(&.approval?).id
    chat.decline(id)
    response = chat.complete

    ChatToolApprovalSpec.executions.should be_empty
    denial = chat.messages.find!(&.tool_result?)
    denial.content.to_s.should contain("denied the dangerous tool call")
    denial.tool_call_id.should eq(id)
    response.try(&.content).should eq("All done")
  end

  it "does not carry bang aliases" do
    chat = ChatSpec.chat

    chat.responds_to?(:approve!).should be_false
    chat.responds_to?(:deny!).should be_false
  end

  it "executes immediately when the resolver returns true" do
    chat = ChatToolApprovalSpec.stubbed_chat(ChatToolApprovalSpec.tool_call_message({"call_1" => "dangerous"}),
      ChatToolApprovalSpec.final_message, tools: {ChatToolApprovalSpec::Approving})

    response = chat.ask("Do the thing")

    ChatToolApprovalSpec.executions.should eq(["dangerous"])
    response.content.should eq("All done")
  end

  it "denies without executing when the resolver returns false" do
    chat = ChatToolApprovalSpec.stubbed_chat(ChatToolApprovalSpec.tool_call_message({"call_1" => "dangerous"}),
      ChatToolApprovalSpec.final_message, tools: {ChatToolApprovalSpec::Denying})

    response = chat.ask("Do the thing")

    ChatToolApprovalSpec.executions.should be_empty
    chat.messages.find!(&.tool_result?).content.to_s.should contain("denied")
    response.content.should eq("All done")
  end

  it "consults the resolver lazily, never at definition or registration" do
    chat = ChatToolApprovalSpec.stubbed_chat(ChatToolApprovalSpec.tool_call_message({"call_1" => "dangerous"}),
      ChatToolApprovalSpec.final_message, tools: {ChatToolApprovalSpec::Lazy})
    ChatToolApprovalSpec.resolver_calls.should be_empty

    chat.ask("Do the thing")

    ChatToolApprovalSpec.resolver_calls.uniq.should eq(chat.messages.last.tool_calls.keys)
    (chat.waiting? && chat.pending_questions.any?(&.approval?)).should be_true
    ChatToolApprovalSpec.executions.should be_empty
  end

  it "refuses a new question while the round is parked" do
    chat = ChatToolApprovalSpec.stubbed_chat(ChatToolApprovalSpec.tool_call_message({"call_1" => "dangerous"}),
      ChatToolApprovalSpec.final_message, tools: {ChatToolApprovalSpec::Dangerous})
    chat.ask("Do the thing")

    expect_raises(CrystalLLM::PendingToolCallsError, /dangerous/) { chat.ask("Write an essay instead") }
    chat.messages.count { |message| message.role == "user" }.should eq(1)
  end

  it "refuses a new question while any tool call is unanswered, approval or not" do
    chat = ChatToolApprovalSpec.stubbed_chat(ChatToolApprovalSpec.tool_call_message({"call_1" => "harmless"}),
      tools: {ChatToolApprovalSpec::Harmless})
    chat.ask_later("Do it")
    chat.generate

    expect_raises(CrystalLLM::PendingToolCallsError, /harmless/) { chat.ask_later("Another thing") }
  end

  it "lists the pending approvals as ToolCall objects" do
    chat = ChatToolApprovalSpec.stubbed_chat(ChatToolApprovalSpec.tool_call_message({"call_1" => "dangerous"}),
      ChatToolApprovalSpec.final_message, tools: {ChatToolApprovalSpec::Dangerous})
    chat.ask("Do the thing")

    chat.pending_questions.select(&.approval?).map(&.id).should eq(chat.messages.last.tool_calls.keys)
    chat.pending_questions.first.tool_call.try(&.name).should eq("dangerous")

    chat.approve(chat.pending_questions.find!(&.approval?))
    chat.complete

    chat.pending_questions.select(&.approval?).should be_empty
  end

  it "shows what the chat is waiting for in inspect" do
    chat = ChatToolApprovalSpec.stubbed_chat(ChatToolApprovalSpec.tool_call_message({"call_1" => "dangerous"}),
      ChatToolApprovalSpec.final_message, tools: {ChatToolApprovalSpec::Dangerous})
    chat.ask("Do the thing")

    chat.inspect.should contain(%(awaiting_approval: ["dangerous"]))

    chat.approve(chat.pending_questions.find!(&.approval?).id)
    chat.complete

    chat.inspect.should_not contain("awaiting_approval")
  end

  it "runs tools that need no approval and parks only the one that does" do
    chat = ChatToolApprovalSpec.stubbed_chat(
      ChatToolApprovalSpec.tool_call_message({"call_a" => "harmless", "call_b" => "dangerous"}),
      ChatToolApprovalSpec.final_message,
      tools: {ChatToolApprovalSpec::Harmless, ChatToolApprovalSpec::Dangerous}
    )

    chat.ask("Do both things")

    ChatToolApprovalSpec.executions.should eq(["harmless"])
    (chat.waiting? && chat.pending_questions.any?(&.approval?)).should be_true

    chat.approve(chat.pending_questions.find!(&.approval?).id)
    response = chat.complete

    ChatToolApprovalSpec.executions.should eq(%w[harmless dangerous])
    response.try(&.content).should eq("All done")
  end

  it "returns the assistant message holding the pending call after another tool ran" do
    chat = ChatToolApprovalSpec.stubbed_chat(
      ChatToolApprovalSpec.tool_call_message({"call_a" => "harmless", "call_b" => "dangerous"}),
      ChatToolApprovalSpec.final_message,
      tools: {ChatToolApprovalSpec::Harmless, ChatToolApprovalSpec::Dangerous}
    )

    response = chat.ask("Do both things")

    chat.messages.last.role.should eq("tool")
    response.role.should eq("assistant")
    response.tool_calls.values.map(&.name).should eq(%w[harmless dangerous])
    response.tool_calls.values.should contain(chat.pending_questions.find!(&.approval?).tool_call)
    chat.complete.should be(response)
  end
end
