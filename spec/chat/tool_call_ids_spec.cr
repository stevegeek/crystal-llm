# Crystal-only: Chat::ToolCallIds.

require "../spec_helper"

private def call(id : String?, provider_call_id : String? = nil, name : String = "weather")
  CrystalLLM::ToolCall.new(id: id, provider_call_id: provider_call_id, name: name,
    arguments: {} of String => JSON::Any)
end

private def assistant(*calls : CrystalLLM::ToolCall)
  CrystalLLM::Message.new(role: "assistant", content: nil, tool_calls: calls.to_a)
end

describe CrystalLLM::Chat::ToolCallIds do
  it "leaves a message without tool calls alone" do
    message = CrystalLLM::Message.new(role: "assistant", content: "Hi")

    CrystalLLM::Chat::ToolCallIds.new.assign(message).should be(message)
  end

  it "gives each provider call an id of its own and keeps the provider's" do
    ids = CrystalLLM::Chat::ToolCallIds.new
    assigned = ids.assign(assistant(call("call_1"), call("call_2")))
    again = ids.assign(assistant(call("call_1")))

    assigned.tool_calls.map(&.provider_call_id).should eq(%w[call_1 call_2])
    assigned.tool_calls.map(&.id).uniq!.size.should eq(2)
    (assigned.tool_calls.map(&.id) & %w[call_1 call_2]).should be_empty
    assigned.tool_calls.keys.should eq(assigned.tool_calls.map(&.id))
    again.tool_calls.first.id.should eq(assigned.tool_calls.first.id)
  end

  it "derives the same ids from the same namespace" do
    first = CrystalLLM::Chat::ToolCallIds.new(namespace: ["fake", "batch_1", "0"]).assign(assistant(call("call_1")))
    second = CrystalLLM::Chat::ToolCallIds.new(namespace: ["fake", "batch_1", "0"]).assign(assistant(call("call_1")))
    other = CrystalLLM::Chat::ToolCallIds.new(namespace: ["fake", "batch_1", "1"]).assign(assistant(call("call_1")))

    first.tool_calls.first.id.should eq(second.tool_calls.first.id)
    first.tool_calls.first.id.should_not eq(other.tool_calls.first.id)
    first.tool_calls.first.id.to_s.size.should eq(64)
  end

  it "hashes an integer part as ruby_llm does, unquoted" do
    assigned = CrystalLLM::Chat::ToolCallIds.new(namespace: ["fake", "batch_1", 0]).assign(assistant(call("call_1")))

    # Digest::SHA256.hexdigest(JSON.generate(["fake", "batch_1", 0, "call_1"])) in Ruby.
    assigned.tool_calls.first.id.should eq(Digest::SHA256.hexdigest(%(["fake","batch_1",0,"call_1"])))
  end

  it "answers the call a result names, by our id or the provider's" do
    ids = CrystalLLM::Chat::ToolCallIds.new
    request = ids.assign(assistant(call("call_1"), call("call_2")))
    ours = request.tool_calls.map(&.id)
    by_provider = CrystalLLM::Message.new(role: "tool", content: "sunny", tool_call_id: "call_2")
    by_ours = CrystalLLM::Message.new(role: "tool", content: "sunny", tool_call_id: ours.first)
    stray = CrystalLLM::Message.new(role: "tool", content: "sunny", tool_call_id: "call_9")

    CrystalLLM::Chat::ToolCallIds.answer(by_provider, [request]).tool_call_id.should eq(ours.last)
    CrystalLLM::Chat::ToolCallIds.answer(by_ours, [request]).tool_call_id.should eq(ours.first)
    CrystalLLM::Chat::ToolCallIds.answer(stray, [request]).should be(stray)
    answered = CrystalLLM::Chat::ToolCallIds.answer(by_ours, [request])
    CrystalLLM::Chat::ToolCallIds.answer(by_ours, [request, answered]).should be(by_ours)
  end
end
