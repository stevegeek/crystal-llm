# ported from spec/ruby_llm/chat_unfinished_history_spec.rb @ ruby_llm 2.2.3.
# ruby_llm stubs `complete` on an OpenAI chat; these examples script the
# provider instead, and render on OpenAI where the payload matters.

require "./spec_helper"
require "./support/chat_helpers"

module ChatUnfinishedHistorySpec
  OPENAI     = "gpt-5.6-luna"
  ANTHROPIC  = "claude-haiku-4-5"
  UNFINISHED = %({"error":"The tool call did not finish."})

  class_getter executions = [] of String

  class Lookup < CrystalLLM::Tool
    def name : String
      "lookup"
    end

    def execute
      ChatUnfinishedHistorySpec.executions << "lookup"
      "found"
    end
  end

  class Dangerous < CrystalLLM::Tool
    requires_approval

    def name : String
      "dangerous"
    end

    def execute
      "done"
    end
  end

  # A state that reports the inputs of `states` as the calls' inputs.
  class InputState < CrystalLLM::Chat::ToolCallState
    def initialize(@states : Hash(String, CrystalLLM::Chat::ToolCallState::Input))
    end

    def input(tool_call : CrystalLLM::ToolCall) : CrystalLLM::Chat::ToolCallState::Input?
      @states[tool_call.id]?
    end
  end

  def self.tool_call(id : String, name : String = "lookup") : CrystalLLM::ToolCall
    CrystalLLM::ToolCall.new(id: id, name: name)
  end

  def self.round(*calls : CrystalLLM::ToolCall) : CrystalLLM::Message
    CrystalLLM::Message.new(role: :assistant, content: "", tool_calls: calls.to_a)
  end

  def self.tool_result(id : String) : CrystalLLM::Message
    CrystalLLM::Message.new(role: :tool, content: "found", tool_call_id: id)
  end

  def self.placeholder : CrystalLLM::Message
    CrystalLLM::Message.new(role: :assistant, content: "")
  end

  def self.user(content : String) : CrystalLLM::Message
    CrystalLLM::Message.new(role: :user, content: content)
  end

  def self.chat_with(*history : CrystalLLM::Message) : {CrystalLLM::Chat, Array(ChatSpec::Call)}
    reply = Proc(ChatSpec::Call, CrystalLLM::Message).new do |_call|
      CrystalLLM::Message.new(role: :assistant, content: "Answered", input_tokens: 1, output_tokens: 1)
    end
    calls = ChatSpec.script(Array.new(5) { reply.as(ChatSpec::Reply) })
    chat = ChatSpec.scripted_chat.with_tools(Lookup, Dangerous)
    history.each { |message| chat.add_message(message) }
    {chat, calls}
  end

  def self.sent(call : ChatSpec::Call) : Array(Array(String))
    call.messages.map { |message| [message.role, message.content, message.tool_call_id].compact }
  end

  # An OpenAI Responses chat whose MCP approval request the user moved past.
  def self.moved_past_chat : CrystalLLM::Chat
    CrystalLLM::Provider.register(:openai, CrystalLLM::Providers::OpenAI)
    CrystalLLM.config.openai_api_key = "test-key"
    chat = CrystalLLM.chat(model: OPENAI, provider: :openai, protocol: :responses)
    remote = CrystalLLM::ToolCall.new(id: "mcpr_1", name: "search", remote: true)
    chat.add_message(role: :user, content: "Search the docs")
    chat.add_message(CrystalLLM::Message.new(role: :assistant, content: "", tool_calls: [remote],
      raw_content: JSON::Any.new([request_item])))
    chat.add_message(role: :user, content: "Never mind")
    chat
  end

  def self.request_item : JSON::Any
    JSON.parse(%({"type": "mcp_approval_request", "id": "mcpr_1", "name": "search", "arguments": "{}", "server_label": "docs"}))
  end
end

describe CrystalLLM::Chat do
  before_each { ChatUnfinishedHistorySpec.executions.clear }

  it "leaves blank assistant messages out of a request" do
    chat, calls = ChatUnfinishedHistorySpec.chat_with(ChatUnfinishedHistorySpec.user("Hi"),
      ChatUnfinishedHistorySpec.placeholder)

    chat.ask("Still there?")

    ChatUnfinishedHistorySpec.sent(calls.last).should eq([["user", "Hi"], ["user", "Still there?"]])
    chat.messages.map(&.role).should eq(%w[user assistant user assistant])
  end

  it "answers a call the conversation moved past as unfinished" do
    chat, calls = ChatUnfinishedHistorySpec.chat_with(ChatUnfinishedHistorySpec.user("Look twice"),
      ChatUnfinishedHistorySpec.round(ChatUnfinishedHistorySpec.tool_call("a"), ChatUnfinishedHistorySpec.tool_call("b")),
      ChatUnfinishedHistorySpec.tool_result("a"), ChatUnfinishedHistorySpec.placeholder,
      ChatUnfinishedHistorySpec.user("Hello?"))

    chat.complete

    ChatUnfinishedHistorySpec.sent(calls.last).should eq([["user", "Look twice"], ["assistant", ""],
                                                          ["tool", "found", "a"],
                                                          ["tool", ChatUnfinishedHistorySpec::UNFINISHED, "b"],
                                                          ["user", "Hello?"]])
    chat.messages.count(&.tool_result?).should eq(1)
    ChatUnfinishedHistorySpec.executions.should be_empty
  end

  it "runs the calls a crash left unfinished in the last round when the chat resumes" do
    chat, calls = ChatUnfinishedHistorySpec.chat_with(ChatUnfinishedHistorySpec.user("Look twice"),
      ChatUnfinishedHistorySpec.round(ChatUnfinishedHistorySpec.tool_call("a"), ChatUnfinishedHistorySpec.tool_call("b")),
      ChatUnfinishedHistorySpec.tool_result("a"), ChatUnfinishedHistorySpec.placeholder)

    chat.complete?.should be_false
    expect_raises(CrystalLLM::PendingToolCallsError, /lookup/) { chat.ask_later("Hello?") }

    chat.complete.try(&.content).should eq("Answered")
    ChatUnfinishedHistorySpec.executions.should eq(["lookup"])
    ChatUnfinishedHistorySpec.sent(calls.last).should eq([["user", "Look twice"], ["assistant", ""],
                                                          ["tool", "found", "a"], ["tool", "found", "b"]])
  end

  it "leaves a call that waits on approval unanswered" do
    chat, calls = ChatUnfinishedHistorySpec.chat_with(ChatUnfinishedHistorySpec.user("Do it"),
      ChatUnfinishedHistorySpec.round(ChatUnfinishedHistorySpec.tool_call("a", "dangerous")))

    chat.complete.should be(chat.messages.last)
    (chat.waiting? && chat.pending_questions.any?(&.approval?)).should be_true

    chat.generate

    ChatUnfinishedHistorySpec.sent(calls.last).should eq([["user", "Do it"], ["assistant", ""]])
  end

  it "leaves a call that waits on input or a task unanswered" do
    states = {
      "a" => JSON.parse(%({"requests": [{"key": "environment", "response": null}]})).as_h,
      "b" => JSON.parse(%({"task": {"taskId": "task-1"}})).as_h,
    }
    chat, calls = ChatUnfinishedHistorySpec.chat_with(ChatUnfinishedHistorySpec.user("Deploy"),
      ChatUnfinishedHistorySpec.round(ChatUnfinishedHistorySpec.tool_call("a"), ChatUnfinishedHistorySpec.tool_call("b")))
    chat.tool_call_state = ChatUnfinishedHistorySpec::InputState.new(states)

    chat.waiting?.should be_true

    chat.generate

    ChatUnfinishedHistorySpec.sent(calls.last).should eq([["user", "Deploy"], ["assistant", ""]])
  end

  it "answers a call that waited on approval as unfinished once the conversation moved past it" do
    chat, calls = ChatUnfinishedHistorySpec.chat_with(ChatUnfinishedHistorySpec.user("Do it"),
      ChatUnfinishedHistorySpec.round(ChatUnfinishedHistorySpec.tool_call("a", "dangerous")),
      ChatUnfinishedHistorySpec.placeholder, ChatUnfinishedHistorySpec.user("Never mind"))

    chat.complete

    ChatUnfinishedHistorySpec.sent(calls.last).should eq([["user", "Do it"], ["assistant", ""],
                                                          ["tool", ChatUnfinishedHistorySpec::UNFINISHED, "a"],
                                                          ["user", "Never mind"]])
  end

  it "leaves the calls of the latest round for the loop to run" do
    chat, calls = ChatUnfinishedHistorySpec.chat_with(ChatUnfinishedHistorySpec.user("Look"),
      ChatUnfinishedHistorySpec.round(ChatUnfinishedHistorySpec.tool_call("a")))

    chat.generate

    ChatUnfinishedHistorySpec.sent(calls.last).should eq([["user", "Look"], ["assistant", ""]])
    ChatUnfinishedHistorySpec.executions.should be_empty
  end

  describe "a provider-executed call the conversation moved past" do
    it "is refused the way the provider expects" do
      chat = ChatUnfinishedHistorySpec.moved_past_chat

      chat.render["input"].should eq(JSON::Any.new([
        JSON.parse(%({"role": "user", "content": "Search the docs"})),
        ChatUnfinishedHistorySpec.request_item,
        JSON.parse(%({"type": "mcp_approval_response", "approval_request_id": "mcpr_1", "approve": false})),
        JSON.parse(%({"role": "user", "content": "Never mind"})),
      ]))
    end

    it "is answered as unfinished after a move to another provider" do
      chat = ChatUnfinishedHistorySpec.moved_past_chat
      CrystalLLM::Provider.register(:anthropic, CrystalLLM::Providers::Anthropic)
      CrystalLLM.config.anthropic_api_key = "test-key"
      messages = chat.with_model(ChatUnfinishedHistorySpec::ANTHROPIC, provider: :anthropic).render["messages"]

      messages[2].should eq(JSON.parse({
        role:    "user",
        content: [{type: "tool_result", tool_use_id: "mcpr_1",
                   content: [{type: "text", text: ChatUnfinishedHistorySpec::UNFINISHED}]}],
      }.to_json))
    end
  end

  it "keeps an empty answer from the model as the end of the conversation" do
    chat, calls = ChatUnfinishedHistorySpec.chat_with(ChatUnfinishedHistorySpec.user("Hi"),
      CrystalLLM::Message.new(role: :assistant, content: "", finish_reason: :stop, output_tokens: 0))

    chat.complete?.should be_true

    chat.complete

    calls.should be_empty
  end
end
