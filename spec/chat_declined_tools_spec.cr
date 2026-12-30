# ported from spec/ruby_llm/chat_declined_tools_spec.rb @ ruby_llm 2.3.0.
# ruby_llm stubs `provider.complete` and `ToolCallState#claim`; these
# examples script the provider and give the chat a ToolCallState subclass
# (before the decision is recorded, since the state holds decisions). The
# upstream `Timeout.timeout(5)` guards are left out.

require "./spec_helper"
require "./support/chat_helpers"

module ChatDeclinedToolsSpec
  class IssueRefund < CrystalLLM::Tool
    description "Refunds an order"
    requires_approval

    def self.tool_name : String
      "issue_refund"
    end

    def execute(order_id : String)
      "Refunded #{order_id}"
    end
  end

  class Lookup < CrystalLLM::Tool
    description "Refunds an order, now without asking"

    def self.tool_name : String
      "issue_refund"
    end

    def execute(order_id : String)
      "Refunded #{order_id}"
    end
  end

  class RefundAgent < CrystalLLM::Agent
    tools IssueRefund
  end

  class PickSeat < CrystalLLM::Tool
    description "Asks for a seat"

    def self.tool_name : String
      "pick_seat"
    end

    def execute
      "Seat #{ask("Window or aisle?")}"
    end
  end

  # Claims nothing, as when another process holds every call.
  class ClaimNothing < CrystalLLM::Chat::ToolCallState
    def claim(requested : Array(String?), *, executing : Array(String?) = [] of String?,
              & : -> Hash(CrystalLLM::ToolCall, Int32 | Float64)) : Array(String?)
      [] of String?
    end
  end

  # Claims nothing the first time, then everything.
  class StallOnce < CrystalLLM::Chat::ToolCallState
    @stalled = false

    def claim(requested : Array(String?), *, executing : Array(String?) = [] of String?,
              & : -> Hash(CrystalLLM::ToolCall, Int32 | Float64)) : Array(String?)
      return requested if @stalled

      @stalled = true
      [] of String?
    end
  end

  def self.done : CrystalLLM::Message
    CrystalLLM::Message.new(role: :assistant, content: "Done", input_tokens: 1, output_tokens: 1)
  end

  def self.refund_call(id : String = "call_1") : CrystalLLM::Message
    tool_call = CrystalLLM::ToolCall.new(id: id, name: "issue_refund", arguments: {"order_id" => JSON::Any.new("42")})
    CrystalLLM::Message.new(role: :assistant, content: "", tool_calls: [tool_call])
  end

  # Scripts the provider to answer with *responses*, then "Done", and
  # returns the messages of each request.
  def self.stub_model(*responses : CrystalLLM::Message) : Array(Array(CrystalLLM::Message))
    seen = [] of Array(CrystalLLM::Message)
    queue = responses.to_a
    reply = Proc(ChatSpec::Call, CrystalLLM::Message).new do |call|
      seen << call.messages.dup
      queue.shift? || done
    end
    ChatSpec.script(Array.new(10) { reply.as(ChatSpec::Reply) })
    seen
  end

  def self.paused(chat : CrystalLLM::Chat) : CrystalLLM::Chat
    chat.ask("Refund order 42")
    chat.pending_questions.size.should eq(1)
    chat.pending_questions.first.approval?.should be_true
    chat
  end

  def self.refusal(chat : CrystalLLM::Chat) : String?
    chat.messages.find!(&.tool_result?).content
  end
end

describe CrystalLLM::Chat do
  {
    "no note"       => {nil, %({"error":"The user denied the issue_refund tool call."})},
    "a String note" => {"The order shipped already", %({"error":"The order shipped already"})},
    "a Hash"        => { {"error" => "Denied", "reason" => "Wrong account"}, %({"error":"Denied","reason":"Wrong account"}) },
  }.each do |described, (note, result)|
    it "refuses a call declined with #{described} once its tool is gone, and asks the model" do
      requests = ChatDeclinedToolsSpec.stub_model(ChatDeclinedToolsSpec.refund_call)
      chat = ChatDeclinedToolsSpec.paused(ChatSpec.scripted_chat.with_tools(ChatDeclinedToolsSpec::IssueRefund))
      if note
        chat.decline(chat.pending_questions.first, note)
      else
        chat.decline(chat.pending_questions.first)
      end

      chat.with_tools(nil)
      chat.waiting?.should be_false
      chat.pending_questions.should be_empty
      chat.complete.try(&.content).should eq("Done")

      ChatDeclinedToolsSpec.refusal(chat).should eq(result)
      requests.size.should eq(2)
    end
  end

  it "refuses a declined call whose tool no longer asks for approval" do
    requests = ChatDeclinedToolsSpec.stub_model(ChatDeclinedToolsSpec.refund_call)
    chat = ChatDeclinedToolsSpec.paused(ChatSpec.scripted_chat.with_tools(ChatDeclinedToolsSpec::IssueRefund))
    chat.decline(chat.pending_questions.first, "The order shipped already")

    chat.with_tools(nil).with_tools(ChatDeclinedToolsSpec::Lookup)
    chat.complete

    ChatDeclinedToolsSpec.refusal(chat).should eq(%({"error":"The order shipped already"}))
    requests.size.should eq(2)
  end

  it "refuses a call declined on an agent once the agent's tools leave it out" do
    requests = ChatDeclinedToolsSpec.stub_model(ChatDeclinedToolsSpec.refund_call)
    agent = ChatDeclinedToolsSpec::RefundAgent.new(model: "scripted-1")
    ChatDeclinedToolsSpec.paused(agent.chat)
    agent.decline(agent.pending_questions.first)

    agent.with_tools(nil)
    agent.complete

    ChatDeclinedToolsSpec.refusal(agent.chat).should eq(%({"error":"The user denied the issue_refund tool call."}))
    requests.size.should eq(2)
  end

  it "stops a resume that makes no progress instead of spinning" do
    requests = ChatDeclinedToolsSpec.stub_model(ChatDeclinedToolsSpec.refund_call)
    chat = ChatDeclinedToolsSpec.paused(ChatSpec.scripted_chat.with_tools(ChatDeclinedToolsSpec::IssueRefund))
    question = chat.pending_questions.first
    chat.tool_call_state = ChatDeclinedToolsSpec::ClaimNothing.new
    chat.decline(question)

    expect_raises(Exception, /no progress on tool calls #{question.id}/) { chat.complete }
    requests.size.should eq(1)
  end

  it "goes on after a round that stalls once, as when another process just let its claim go" do
    ChatDeclinedToolsSpec.stub_model(ChatDeclinedToolsSpec.refund_call)
    chat = ChatDeclinedToolsSpec.paused(ChatSpec.scripted_chat.with_tools(ChatDeclinedToolsSpec::IssueRefund))
    question = chat.pending_questions.first
    chat.tool_call_state = ChatDeclinedToolsSpec::StallOnce.new
    chat.decline(question)

    chat.complete.try(&.content).should eq("Done")
    ChatDeclinedToolsSpec.refusal(chat).should eq(%({"error":"The user denied the issue_refund tool call."}))
  end

  it "returns the waiting chat when a call that stalled once then pauses" do
    call = CrystalLLM::ToolCall.new(id: "call_seat", name: "pick_seat", arguments: {} of String => JSON::Any)
    ChatDeclinedToolsSpec.stub_model(CrystalLLM::Message.new(role: :assistant, content: "", tool_calls: [call]))
    chat = ChatSpec.scripted_chat.with_tools(ChatDeclinedToolsSpec::PickSeat)
    chat.tool_call_state = ChatDeclinedToolsSpec::StallOnce.new

    chat.ask("Book a seat")

    chat.waiting?.should be_true
    chat.pending_questions.size.should eq(1)
    chat.pending_questions.first.message.should eq("Window or aisle?")
  end
end
