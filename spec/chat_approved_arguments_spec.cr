# ported from spec/ruby_llm/chat_approved_arguments_spec.rb @ ruby_llm 2.3.0
# ruby_llm stubs `provider.complete`; these examples script the provider.
# "refuses false as arguments" raises for a Bool here, as for an Array. A
# tool gets its own copy of each String, which it cannot change in place, so
# "notes the approved arguments as they were before the tool changed them"
# changes the arguments in a before_tool_call callback instead.

require "./spec_helper"
require "./support/chat_helpers"

module ChatApprovedArgumentsSpec
  class_getter executions = [] of {String, Int32}

  abstract class Base < CrystalLLM::Tool
    def self.tool_name : String
      "refund"
    end

    private def run(order_id : String, amount : Int32) : String
      ChatApprovedArgumentsSpec.executions << {order_id, amount}
      "refunded #{amount}"
    end
  end

  class Refund < Base
    requires_approval

    def execute(order_id : String, amount : Int32)
      run(order_id, amount)
    end
  end

  class Failing < Base
    requires_approval

    def execute(order_id : String, amount : Int32)
      {error: "Card declined"}
    end
  end

  class FailingWithNote < Base
    requires_approval

    def execute(order_id : String, amount : Int32)
      {error: "Card declined", arguments_note: "from the tool"}
    end
  end

  class Searching < Base
    requires_approval

    def execute(order_id : String, amount : Int32)
      CrystalLLM::SearchResults.new(title: "Policy", text: "Refunds within 30 days")
    end
  end

  class Halting < Base
    requires_approval

    def execute(order_id : String, amount : Int32)
      halt("refunded #{amount}")
    end
  end

  def self.amount(call : CrystalLLM::ToolCall) : Int64
    call.arguments["amount"].as_i64
  end

  # Approves small amounts, leaving others to a person.
  class SmallApproved < Base
    requires_approval { |tool_call| ChatApprovedArgumentsSpec.amount(tool_call) <= 100 ? true : nil }

    def execute(order_id : String, amount : Int32)
      run(order_id, amount)
    end
  end

  # Decides every amount.
  class SmallOnly < Base
    requires_approval { |tool_call| ChatApprovedArgumentsSpec.amount(tool_call) <= 100 }

    def execute(order_id : String, amount : Int32)
      run(order_id, amount)
    end
  end

  # Needs approval over 100, which it denies.
  class Conditional < Base
    requires_approval { |tool_call| ChatApprovedArgumentsSpec.amount(tool_call) > 100 ? false : nil }

    def requires_approval?(tool_call : CrystalLLM::ToolCall? = nil) : Bool
      ChatApprovedArgumentsSpec.amount(tool_call.not_nil!) > 100
    end

    def execute(order_id : String, amount : Int32)
      run(order_id, amount)
    end
  end

  # A state whose arguments another process changes as the call starts.
  class ChangingState < CrystalLLM::Chat::ToolCallState
    def initialize(@changed : Hash(String, JSON::Any)?)
      super()
    end

    def started(tool_call : CrystalLLM::ToolCall) : Nil
      record_approved_arguments(tool_call.id, @changed)
    end
  end

  def self.arguments(amount : Int32) : Hash(String, JSON::Any)
    {"order_id" => JSON::Any.new("42"), "amount" => JSON::Any.new(amount.to_i64)}
  end

  def self.calls(id : String, name : String = "refund", *, remote : Bool = false,
                 amount : Int32 = 500) : CrystalLLM::Message
    call = CrystalLLM::ToolCall.new(id: id, name: name, arguments: arguments(amount), remote: remote)
    CrystalLLM::Message.new(role: :assistant, content: "", tool_calls: [call])
  end

  def self.chat(tool : CrystalLLM::Tool.class | Nil = Refund) : CrystalLLM::Chat
    ChatSpec.script
    chat = ChatSpec.scripted_chat
    tool ? chat.with_tools(tool) : chat
  end

  def self.stubbed_chat(*responses : CrystalLLM::Message, tool : CrystalLLM::Tool.class = Refund) : CrystalLLM::Chat
    chat = chat(tool)
    ChatSpec.script(responses.to_a + [ChatSpec.answer("All done")])
    chat.ask("Refund order 42")
    chat
  end

  def self.result(chat : CrystalLLM::Chat, id : String) : CrystalLLM::Message
    chat.messages.find! { |message| message.tool_call_id == id }
  end

  def self.pending_id(chat : CrystalLLM::Chat) : String
    chat.pending_questions.first.id.not_nil!
  end

  def self.approved_with(tool : CrystalLLM::Tool.class, amount : Int32 = 50) : CrystalLLM::Message
    approved_with(tool, amount) { }
  end

  def self.approved_with(tool : CrystalLLM::Tool.class, amount : Int32 = 50, & : CrystalLLM::Chat ->) : CrystalLLM::Message
    chat = stubbed_chat(calls("call_1"), tool: tool)
    id = pending_id(chat)
    yield chat
    chat.approve(id, arguments: arguments(amount)).complete
    result(chat, id)
  end

  def self.running_chat(state : CrystalLLM::Chat::ToolCallState = CrystalLLM::Chat::ToolCallState.new) : CrystalLLM::Chat
    chat = chat()
    chat.tool_call_state = state
    chat.add_message(calls("call_1"))
    chat.approve("call_1", arguments: arguments(50))
    chat
  end

  def self.task_input : Hash(String, JSON::Any)
    JSON.parse(%({"task": {"taskId": "t1"}})).as_h
  end
end

describe CrystalLLM::Chat do
  before_each { ChatApprovedArgumentsSpec.executions.clear }

  it "runs an approved call with the arguments given in place of the model" do
    chat = ChatApprovedArgumentsSpec.stubbed_chat(ChatApprovedArgumentsSpec.calls("call_1"))

    chat.approve(ChatApprovedArgumentsSpec.pending_id(chat), arguments: {order_id: "42", amount: 50}).complete

    ChatApprovedArgumentsSpec.executions.should eq([{"42", 50}])
  end

  it "keeps the model call and tells the model the arguments that ran" do
    chat = ChatApprovedArgumentsSpec.stubbed_chat(ChatApprovedArgumentsSpec.calls("call_1"))
    id = ChatApprovedArgumentsSpec.pending_id(chat)

    chat.approve(id, arguments: ChatApprovedArgumentsSpec.arguments(50)).complete

    chat.messages.find!(&.tool_call?).tool_calls[id].not_nil!.arguments.should eq(ChatApprovedArgumentsSpec.arguments(500))
    ChatApprovedArgumentsSpec.result(chat, id).content.should eq(
      %(refunded 50\n\nThe user approved this call with changed arguments: {"amount":50,"order_id":"42"}))
  end

  it "shows the arguments that ran to the tool call callbacks and event" do
    instrumenter = CaptureInstrumenter.new
    CrystalLLM.config.instrumenter = instrumenter
    seen = [] of Hash(String, JSON::Any)
    chat = ChatApprovedArgumentsSpec.stubbed_chat(ChatApprovedArgumentsSpec.calls("call_1"))
    chat.before_tool_call { |tool_call| seen << tool_call.arguments }

    chat.approve(ChatApprovedArgumentsSpec.pending_id(chat), arguments: ChatApprovedArgumentsSpec.arguments(50)).complete

    ran = instrumenter.events.select { |(name, _)| name == "tool_call.crystal_llm" }.map { |(_, payload)| payload["tool_arguments"] }
    seen.should eq([ChatApprovedArgumentsSpec.arguments(50)])
    ran.should eq([ChatApprovedArgumentsSpec.arguments(50)])
  end

  it "approves through the question with arguments" do
    chat = ChatApprovedArgumentsSpec.stubbed_chat(ChatApprovedArgumentsSpec.calls("call_1"))
    question = chat.pending_questions.first

    question.approve(arguments: question.tool_call.not_nil!.arguments.merge({"amount" => JSON::Any.new(50_i64)}))
    chat.complete

    ChatApprovedArgumentsSpec.executions.should eq([{"42", 50}])
  end

  it "runs the model's arguments when approved again without arguments" do
    chat = ChatApprovedArgumentsSpec.stubbed_chat(ChatApprovedArgumentsSpec.calls("call_1"))
    id = ChatApprovedArgumentsSpec.pending_id(chat)

    chat.approve(id, arguments: ChatApprovedArgumentsSpec.arguments(50))
    chat.approve(id).complete

    ChatApprovedArgumentsSpec.executions.should eq([{"42", 500}])
    ChatApprovedArgumentsSpec.result(chat, id).content.should eq("refunded 500")
  end

  it "applies the arguments to the approved call only" do
    chat = ChatApprovedArgumentsSpec.stubbed_chat(ChatApprovedArgumentsSpec.calls("call_1"),
      ChatApprovedArgumentsSpec.calls("call_2"))

    chat.approve(ChatApprovedArgumentsSpec.pending_id(chat), remember: true,
      arguments: ChatApprovedArgumentsSpec.arguments(50)).complete

    ChatApprovedArgumentsSpec.executions.should eq([{"42", 50}, {"42", 500}])
  end

  it "refuses arguments for a remote call, which the provider runs" do
    chat = ChatApprovedArgumentsSpec.chat(nil)
    chat.add_message(ChatApprovedArgumentsSpec.calls("call_1", "deploy", remote: true))

    expect_raises(ArgumentError, /deploy runs on the provider/) { chat.approve("call_1", arguments: {env: "staging"}) }
    chat.pending_questions.map(&.id).should eq(["call_1"])
  end

  it "refuses arguments that are not a Hash" do
    chat = ChatApprovedArgumentsSpec.chat
    chat.add_message(ChatApprovedArgumentsSpec.calls("call_1"))

    expect_raises(ArgumentError, /must be a Hash, not Array/) { chat.approve("call_1", arguments: ["50"]) }
  end

  it "refuses arguments for an unknown call" do
    expect_raises(ArgumentError, /Unknown tool call/) do
      ChatApprovedArgumentsSpec.chat.approve("missing", arguments: {} of String => JSON::Any)
    end
  end

  it "refuses arguments on an approval no chat asked" do
    question = CrystalLLM::Question.approval(CrystalLLM::ToolCall.new(id: "call_1", name: "refund"), chat: nil)

    expect_raises(ArgumentError, /Only a chat/) { question.approve(arguments: {} of String => JSON::Any) }
  end

  it "accepts an approval no chat asked without arguments" do
    question = CrystalLLM::Question.approval(CrystalLLM::ToolCall.new(id: "call_1", name: "refund"), chat: nil)

    question.approve.response.should eq(CrystalLLM::Question::ACCEPTED)
  end

  it "keeps arguments approved on a copy of the chat to the copy" do
    chat = ChatApprovedArgumentsSpec.stubbed_chat(ChatApprovedArgumentsSpec.calls("call_1"))
    id = ChatApprovedArgumentsSpec.pending_id(chat)
    chat.approve(id)
    branch = chat.dup

    branch.approve(id, arguments: ChatApprovedArgumentsSpec.arguments(50))
    chat.complete

    ChatApprovedArgumentsSpec.executions.should eq([{"42", 500}])
  end

  it "refuses false as arguments instead of running the model arguments" do
    chat = ChatApprovedArgumentsSpec.stubbed_chat(ChatApprovedArgumentsSpec.calls("call_1"))
    question = chat.pending_questions.first

    expect_raises(ArgumentError, /not Bool/) { chat.approve(question.id.not_nil!, arguments: false) }
    expect_raises(ArgumentError, /not Bool/) { question.approve(arguments: false) }
    ChatApprovedArgumentsSpec.executions.should be_empty
  end

  it "keeps an error result a JSON object with the note in a field of its own" do
    result = ChatApprovedArgumentsSpec.approved_with(ChatApprovedArgumentsSpec::Failing)

    result.tool_error_message.should eq("Card declined")
    JSON.parse(result.content.to_s)["arguments_note"].as_s.should contain(%("amount":50))
  end

  it "keeps search results parseable when it adds the note" do
    result = ChatApprovedArgumentsSpec.approved_with(ChatApprovedArgumentsSpec::Searching)

    results = CrystalLLM::SearchResults.from_content(result.content).not_nil!.results
    results.map(&.["title"]).should eq(["Policy", "Approved arguments"])
    results.last["text"].as_s.should contain(%("amount":50))
  end

  it "notes the approved arguments as they were before they were changed" do
    result = ChatApprovedArgumentsSpec.approved_with(ChatApprovedArgumentsSpec::Refund) do |chat|
      chat.before_tool_call { |tool_call| tool_call.arguments["order_id"] = JSON::Any.new("42-mutated") }
    end

    result.content.to_s.should end_with(%({"amount":50,"order_id":"42"}))
  end

  it "does not claim a call ran when a callback skipped it" do
    result = ChatApprovedArgumentsSpec.approved_with(ChatApprovedArgumentsSpec::Refund) do |chat|
      chat.around_tool_call { |_tool_call, _run| nil }
    end

    ChatApprovedArgumentsSpec.executions.should be_empty
    result.content.to_s.should contain("approved this call with changed arguments")
    result.content.to_s.should_not contain("ran with")
  end

  it "asks the approval resolver about the arguments the person approved" do
    ChatApprovedArgumentsSpec.approved_with(ChatApprovedArgumentsSpec::SmallApproved)

    ChatApprovedArgumentsSpec.executions.should eq([{"42", 50}])
  end

  it "keeps the approval resolver in charge of the arguments the person approved" do
    chat = ChatApprovedArgumentsSpec.stubbed_chat(ChatApprovedArgumentsSpec.calls("call_1"),
      tool: ChatApprovedArgumentsSpec::SmallApproved)

    chat.approve(ChatApprovedArgumentsSpec.pending_id(chat), arguments: ChatApprovedArgumentsSpec.arguments(5000)).complete

    ChatApprovedArgumentsSpec.executions.should be_empty
  end

  it "adds the note to the result a tool halts with" do
    result = ChatApprovedArgumentsSpec.approved_with(ChatApprovedArgumentsSpec::Halting)

    result.content.to_s.should start_with("refunded 50")
    result.content.to_s.should end_with(%({"amount":50,"order_id":"42"}))
    result.finish_reason.should eq("halted")
  end

  it "keeps a Hash result's own arguments_note and its error beside the note" do
    result = ChatApprovedArgumentsSpec.approved_with(ChatApprovedArgumentsSpec::FailingWithNote)

    result.tool_error_message.should eq("Card declined")
    content = JSON.parse(result.content.to_s)
    content["arguments_note"].should eq("from the tool")
    content["approved_arguments_note"].as_s.should end_with(%(changed arguments: {"amount":50,"order_id":"42"}))
  end

  it "asks whether the approved arguments need approval, not the model arguments" do
    chat = ChatApprovedArgumentsSpec.chat(ChatApprovedArgumentsSpec::Conditional)
    chat.add_message(ChatApprovedArgumentsSpec.calls("call_1", amount: 50))

    chat.approve("call_1", arguments: ChatApprovedArgumentsSpec.arguments(5000))
    chat.run_tools

    ChatApprovedArgumentsSpec.executions.should be_empty
    ChatApprovedArgumentsSpec.result(chat, "call_1").content.to_s.should contain("denied")
  end

  it "checks the approval again when the arguments change before the call runs" do
    chat = ChatApprovedArgumentsSpec.chat(ChatApprovedArgumentsSpec::Conditional)
    chat.tool_call_state = ChatApprovedArgumentsSpec::ChangingState.new(ChatApprovedArgumentsSpec.arguments(5000))
    chat.add_message(ChatApprovedArgumentsSpec.calls("call_1", amount: 50))

    chat.run_tools

    ChatApprovedArgumentsSpec.executions.should be_empty
    ChatApprovedArgumentsSpec.result(chat, "call_1").tool_error_message.to_s
      .should contain("not approved with the arguments")
  end

  it "checks the approval again when the approved arguments are cleared before the call runs" do
    chat = ChatApprovedArgumentsSpec.chat(ChatApprovedArgumentsSpec::SmallOnly)
    chat.tool_call_state = ChatApprovedArgumentsSpec::ChangingState.new(nil)
    chat.add_message(ChatApprovedArgumentsSpec.calls("call_1", amount: 5000))
    chat.approve("call_1", arguments: ChatApprovedArgumentsSpec.arguments(50))

    chat.run_tools

    ChatApprovedArgumentsSpec.executions.should be_empty
    ChatApprovedArgumentsSpec.result(chat, "call_1").tool_error_message.to_s
      .should contain("not approved with the arguments")
  end

  it "keeps the arguments a call started with when it is approved again without arguments" do
    state = CrystalLLM::Chat::ToolCallState.new
    chat = ChatApprovedArgumentsSpec.running_chat(state)
    call = chat.messages.last.tool_calls["call_1"].not_nil!
    state.record_input(call, ChatApprovedArgumentsSpec.task_input)

    chat.approve("call_1")

    state.approved_arguments(call).should eq(ChatApprovedArgumentsSpec.arguments(50))
  end

  it "refuses arguments for a call that already started" do
    state = CrystalLLM::Chat::ToolCallState.new
    chat = ChatApprovedArgumentsSpec.chat
    chat.tool_call_state = state
    chat.add_message(ChatApprovedArgumentsSpec.calls("call_1"))
    state.record_input(chat.messages.last.tool_calls["call_1"].not_nil!, ChatApprovedArgumentsSpec.task_input)

    expect_raises(ArgumentError, /already started/) do
      chat.approve("call_1", arguments: ChatApprovedArgumentsSpec.arguments(50))
    end
  end

  it "keeps the arguments of a running call when it is approved again without arguments" do
    state = CrystalLLM::Chat::ToolCallState.new
    chat = ChatApprovedArgumentsSpec.running_chat(state)
    kept = nil.as(Hash(String, JSON::Any)?)
    chat.before_tool_call do |tool_call|
      chat.approve(tool_call.id.not_nil!)
      kept = state.approved_arguments(tool_call)
    end

    chat.run_tools

    kept.should eq(ChatApprovedArgumentsSpec.arguments(50))
  end

  it "refuses arguments for a running call" do
    chat = ChatApprovedArgumentsSpec.running_chat
    chat.before_tool_call do |tool_call|
      chat.approve(tool_call.id.not_nil!, arguments: ChatApprovedArgumentsSpec.arguments(5))
    end

    expect_raises(ArgumentError, /already started/) { chat.run_tools }
    ChatApprovedArgumentsSpec.executions.should be_empty
  end

  it "accepts arguments again once the round a call started in has stopped" do
    chat = ChatApprovedArgumentsSpec.running_chat
    stop = true
    chat.before_tool_call { raise "stopped" if stop }
    expect_raises(Exception, "stopped") { chat.run_tools }
    stop = false

    chat.approve("call_1", arguments: ChatApprovedArgumentsSpec.arguments(5))
    chat.run_tools

    ChatApprovedArgumentsSpec.executions.should eq([{"42", 5}])
  end

  it "leaves a copy made while a call runs free to approve it with arguments" do
    chat = ChatApprovedArgumentsSpec.running_chat
    copies = [] of CrystalLLM::Chat
    chat.before_tool_call { copies << chat.dup if copies.empty? }
    chat.run_tools

    branch = copies.first
    branch.approve("call_1", arguments: ChatApprovedArgumentsSpec.arguments(5))
    branch.run_tools

    ChatApprovedArgumentsSpec.executions.should eq([{"42", 50}, {"42", 5}])
  end

  it "reports an unavailable tool when the approved call has lost its tool" do
    chat = ChatApprovedArgumentsSpec.chat
    chat.add_message(ChatApprovedArgumentsSpec.calls("call_1"))
    chat.approve("call_1", arguments: ChatApprovedArgumentsSpec.arguments(50))
    chat.with_tools(nil)

    chat.run_tools

    ChatApprovedArgumentsSpec.executions.should be_empty
    ChatApprovedArgumentsSpec.result(chat, "call_1").tool_error_message.to_s.should contain("refund")
  end
end
