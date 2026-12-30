# Crystal-only: Protocol::ReplayedArguments.

require "../spec_helper"

private def replayed_message : CrystalLLM::Message
  CrystalLLM::Message.new(role: "assistant", content: nil, tool_calls: [
    CrystalLLM::ToolCall.new(id: "call_ok", name: "lookup", arguments: json_hash(%({"query": "ada"}))),
    CrystalLLM::ToolCall.new(id: "call_bad", provider_call_id: "fc_bad", name: "lookup", malformed_arguments: "{\"query\":"),
    CrystalLLM::ToolCall.new(id: "call_worse", name: "fetch", malformed_arguments: "nope"),
  ])
end

private def clean_message : CrystalLLM::Message
  CrystalLLM::Message.new(role: "assistant", content: nil, tool_calls: [
    CrystalLLM::ToolCall.new(id: "call_ok", name: "lookup", arguments: json_hash(%({"query": "ada"}))),
  ])
end

private EMPTY = JSON::Any.new({} of String => JSON::Any)

private ENTRIES = <<-JSON
  [{"type": "function_call", "call_id": "call_ok", "arguments": "{\\"query\\":\\"ada\\"}"},
   {"type": "function_call", "call_id": "fc_bad", "arguments": "{\\"query\\":"},
   {"type": "function_call", "id": "call_worse", "arguments": "nope"},
   {"type": "reasoning", "call_id": "fc_bad"},
   "text", null]
  JSON

# ruby_llm 2.3.0 has no spec for Protocol::ReplayedArguments: these follow
# lib/ruby_llm/protocol/replayed_arguments.rb.
describe CrystalLLM::Protocol::ReplayedArguments do
  describe ".malformed_call_ids" do
    it "names the calls whose arguments were not a JSON object, by provider call id" do
      CrystalLLM::Protocol::ReplayedArguments.malformed_call_ids(replayed_message).should eq(%w[fc_bad call_worse])
    end

    it "names none for a message whose calls parsed" do
      CrystalLLM::Protocol::ReplayedArguments.malformed_call_ids(clean_message).should be_empty
    end
  end

  describe ".blank" do
    it "empties the arguments of the entries one id field names" do
      blanked = CrystalLLM::Protocol::ReplayedArguments.blank(JSON.parse(ENTRIES), replayed_message,
        id: "call_id", arguments: "arguments", empty: EMPTY)

      blanked.should eq(JSON.parse(<<-JSON))
        [{"type": "function_call", "call_id": "call_ok", "arguments": "{\\"query\\":\\"ada\\"}"},
         {"type": "function_call", "call_id": "fc_bad", "arguments": {}},
         {"type": "function_call", "id": "call_worse", "arguments": "nope"},
         {"type": "reasoning", "call_id": "fc_bad"},
         "text", null]
        JSON
    end

    it "looks under each of several id fields" do
      blanked = CrystalLLM::Protocol::ReplayedArguments.blank(JSON.parse(ENTRIES), replayed_message,
        id: %w[call_id id], arguments: "arguments", empty: JSON::Any.new("{}"))

      blanked.as_a.map { |entry| entry.as_h?.try(&.["arguments"]?) }.should eq([
        JSON::Any.new(%({"query":"ada"})), JSON::Any.new("{}"), JSON::Any.new("{}"), nil, nil, nil,
      ])
    end

    it "leaves the entries it was given untouched" do
      entries = JSON.parse(ENTRIES)
      CrystalLLM::Protocol::ReplayedArguments.blank(entries, replayed_message, id: "call_id", arguments: "arguments",
        empty: EMPTY)

      entries.should eq(JSON.parse(ENTRIES))
    end

    it "returns the same entries when no call was malformed" do
      entries = JSON.parse(ENTRIES)

      CrystalLLM::Protocol::ReplayedArguments.blank(entries, clean_message, id: "call_id", arguments: "arguments",
        empty: EMPTY).as_a.should be(entries.as_a)
      CrystalLLM::Protocol::ReplayedArguments.blank(entries.as_a, clean_message, id: "call_id",
        arguments: "arguments", empty: EMPTY).should be(entries.as_a)
    end

    it "takes an Array of entries" do
      blanked = CrystalLLM::Protocol::ReplayedArguments.blank(JSON.parse(ENTRIES).as_a, replayed_message,
        id: "id", arguments: "arguments", empty: EMPTY)

      blanked[2].should eq(JSON.parse(%({"type": "function_call", "id": "call_worse", "arguments": {}})))
      blanked[1]["arguments"].should eq(JSON::Any.new("{\"query\":"))
    end

    it "returns anything that is not an array as it is" do
      text = JSON::Any.new("raw text")
      object = JSON.parse(%({"call_id": "fc_bad", "arguments": "nope"}))

      CrystalLLM::Protocol::ReplayedArguments.blank(text, replayed_message, id: "call_id", arguments: "arguments",
        empty: EMPTY).should eq(text)
      CrystalLLM::Protocol::ReplayedArguments.blank(object, replayed_message, id: "call_id", arguments: "arguments",
        empty: EMPTY).should eq(object)
      CrystalLLM::Protocol::ReplayedArguments.blank(nil, replayed_message, id: "call_id", arguments: "arguments",
        empty: EMPTY).should be_nil
    end
  end
end
