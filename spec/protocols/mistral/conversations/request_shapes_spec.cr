# ported from spec/ruby_llm/protocols/mistral/conversations/request_shapes_spec.rb @ ruby_llm 2.3.0.

require "../../../spec_helper"
require "../../../support/mistral_provider"

describe CrystalLLM::Protocols::Mistral::Conversations::RequestShapes do
  it "describes a conversation without its contents" do
    payload = JSON.parse(<<-JSON).as_h
      {
        "model": "mistral-small-latest",
        "inputs": [
          {"type": "message.input", "role": "user", "content": [
            {"type": "text", "text": "secret question"},
            {"type": "image_url", "image_url": "data:image/png;base64,c2VjcmV0"}
          ]},
          {"type": "message.input", "role": "assistant", "content": ""},
          {"type": "function.call", "tool_call_id": "call_1", "name": "lookup", "arguments": "{\\"query\\":\\"secret\\"}"},
          {"type": "function.result", "tool_call_id": "call_1", "result": "secret result"},
          {"type": "message.input", "role": "assistant", "content": "secret answer"},
          {"type": "message.input", "role": "user", "content": "secret follow-up"}
        ],
        "instructions": "secret instruction",
        "completion_args": {},
        "tools": [{"type": "function", "function": {"name": "lookup"}}],
        "store": false,
        "stream": false
      }
      JSON

    shape = MistralSpec.conversations.request_shape(payload).not_nil!

    shape.to_s.should eq(<<-SHAPE)
      mistral, mistral-small-latest, model call 1 of the turn
      payload keys: model, inputs, instructions, completion_args, tools, store, stream
      instructions: text (18 chars)
      #0 user: text (15 chars), image/png (6 bytes)
      #1 assistant: text (0 chars)
      #2 function.call: call lookup (args 18 chars)
      #3 function.result: result lookup (13 chars)
      #4 assistant: text (13 chars)
      #5 user: text (16 chars)
      tools: lookup
      tool round at #1: 1 call, 1 result, paired
      no problems found
      SHAPE
    shape.to_s.should_not contain("secret")
  end

  it "describes replayed output entries, and a result that answers no call" do
    payload = JSON.parse(<<-JSON).as_h
      {
        "inputs": [
          {"type": "message.input", "role": "user", "content": "secret"},
          {"type": "message.output", "content": [
            {"type": "thinking", "thinking": [{"type": "text", "text": "secret"}]},
            {"type": "text", "text": "secret!"}
          ]},
          {"type": "function.result", "tool_call_id": "call_unknown", "result": "secret"},
          {"type": "agent.handoff", "from_agent_id": "ag_1", "to_agent_id": "ag_2"}
        ],
        "tools": [{"type": "function", "function": {"name": "lookup"}}, {"type": "web_search"}],
        "completion_args": {"reasoning_effort": "high"}
      }
      JSON

    shape = MistralSpec.conversations.request_shape(payload).not_nil!

    shape.turns.map(&.to_s).should eq([
      "#0 user: text (6 chars)", "#1 message.output: thinking (6 chars), text (7 chars)",
      "#2 function.result: result (6 chars)", "#3 agent.handoff: agent.handoff",
    ])
    shape.problems.map(&.to_s)
      .should eq(["problem at #2, part 0: result answers no call in the request (call id call_unknown)"])
    shape.thinking_settings.should eq({"reasoning_effort" => JSON::Any.new("high")})
    shape.tool_names.should eq(%w[lookup web_search])
  end

  it "has no shape for a payload without inputs" do
    MistralSpec.conversations.request_shape({"model" => JSON::Any.new("mistral-small-latest")}).should be_nil
  end
end
