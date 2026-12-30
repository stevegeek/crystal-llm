# ported from spec/ruby_llm/chat/tool_call_state_spec.rb @ ruby_llm 2.3.0

require "../spec_helper"
require "../support/chat_helpers"

private def call(id : String, name : String = "lookup", namespace : String? = nil) : CrystalLLM::ToolCall
  CrystalLLM::ToolCall.new(id: id, name: name, namespace: namespace)
end

describe CrystalLLM::Chat::ToolCallState do
  it "keeps the input a call is paused on" do
    state = CrystalLLM::Chat::ToolCallState.new
    input = json_hash(%({"requests": []}))

    state.input(call("1")).should be_nil
    state.record_input(call("1"), input).should eq(input)
    state.input(call("1")).should eq(input)
    state.input(call("2")).should be_nil

    state.record_input(call("1"), nil).should be_nil
    state.input(call("1")).should be_nil
  end

  it "settles the input of a call that is still paused" do
    state = CrystalLLM::Chat::ToolCallState.new
    state.record_input(call("1"), json_hash(%({"requests": []})))

    state.settle(call("1")) { |input| input.merge({"answered" => JSON::Any.new(true)}) }
    state.settle(call("2")) { |input| input.merge({"answered" => JSON::Any.new(true)}) }

    state.input(call("1")).should eq(json_hash(%({"requests": [], "answered": true})))
    state.input(call("2")).should be_nil
  end

  it "runs a block while nothing else settles or decides" do
    state = CrystalLLM::Chat::ToolCallState.new

    state.exclusively { 42 }.should eq(42)
  end

  it "records the decision on a call" do
    state = CrystalLLM::Chat::ToolCallState.new

    state.decision(call("1")).should be_nil
    state.denied?(call("1")).should be_false

    state.record_decision("1", true)
    state.record_decision("2", false)

    state.decision(call("1")).should be_true
    state.denied?(call("1")).should be_false
    state.decision(call("2")).should be_false
    state.denied?(call("2")).should be_true
  end

  it "keeps the note a call was declined with apart from its input" do
    state = CrystalLLM::Chat::ToolCallState.new

    state.decline_note(call("1")).should be_nil
    state.record_decline_note(call("1"), JSON::Any.new("Not on this account"))

    state.decline_note(call("1")).should eq("Not on this account")
    state.input(call("1")).should be_nil
  end

  it "remembers an approval for later calls to the same tool" do
    state = CrystalLLM::Chat::ToolCallState.new
    identity = CrystalLLM::Chat::ToolCallState.remembered_identity(call("1", "lookup", "crm"))

    identity.should eq({"crm", "lookup"})
    state.remembered?(call("2", "lookup", "crm")).should be_false

    state.remember(identity)
    state.remember(identity).size.should eq(1)

    state.remembered?(call("2", "lookup", "crm")).should be_true
    state.remembered?(call("3", "lookup")).should be_false
    state.remembered?(call("4", "other", "crm")).should be_false
  end

  it "spends an escalation once" do
    state = CrystalLLM::Chat::ToolCallState.new

    state.escalation_spent?(call("1")).should be_false
    state.spend_escalation(call("1"))

    state.escalation_spent?(call("1")).should be_true
    state.escalation_spent?(call("2")).should be_false
  end

  it "claims every call it is asked for, in memory, and tracks no runs" do
    state = CrystalLLM::Chat::ToolCallState.new
    ids = ["1", "2"] of String?

    state.claim(ids, executing: ["1"] of String?) { {call("1") => 600} of CrystalLLM::ToolCall => Int32 | Float64 }
      .should eq(ids)
    state.release(ids, RuntimeError.new("stopped"), finished: true).should be_nil
    state.started(call("1")).should be_nil
    state.interrupted?(call("1")).should be_false
    state.running_elsewhere?(call("1")).should be_false
  end

  it "gives a copy of the chat a copy of the state" do
    state = CrystalLLM::Chat::ToolCallState.new
    state.record_input(call("1"), json_hash(%({"requests": []})))
    state.record_decision("1", true)
    state.record_decline_note(call("1"), JSON::Any.new("note"))
    state.remember({nil, "lookup"})
    state.spend_escalation(call("1"))

    copy = state.dup
    copy.record_input(call("2"), json_hash(%({"requests": []})))
    copy.record_decision("2", false)
    copy.record_decline_note(call("2"), JSON::Any.new("other"))
    copy.remember({nil, "other"})
    copy.spend_escalation(call("2"))

    copy.input(call("1")).should eq(json_hash(%({"requests": []})))
    copy.decision(call("1")).should be_true
    copy.decline_note(call("1")).should eq("note")
    copy.remembered?(call("9")).should be_true
    copy.escalation_spent?(call("1")).should be_true
    copy.exclusively { true }.should be_true
    state.input(call("2")).should be_nil
    state.decision(call("2")).should be_nil
    state.decline_note(call("2")).should be_nil
    state.remembered?(call("9", "other")).should be_false
    state.escalation_spent?(call("2")).should be_false
  end

  it "keeps a paused call paused on a copy of the chat, independently of the original" do
    state = CrystalLLM::Chat::ToolCallState.new
    chat = ChatSpec.chat
    chat.add_message(role: :assistant, content: "", tool_calls: {"call_1" => call("call_1", "deploy")})
    chat.tool_call_state = state
    state.record_input(call("call_1"), json_hash(%({"requests": [{"key": "env", "params": {}, "response": null}]})))

    branch = chat.dup
    branch.@tool_call_state.record_input(call("call_1"), nil)

    (chat.waiting? && chat.pending_questions.any? { |question| !question.approval? }).should be_true
    (branch.waiting? && branch.pending_questions.any? { |question| !question.approval? }).should be_false
  end
end
