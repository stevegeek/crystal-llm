# ported from spec/ruby_llm/protocols/mistral/multi_completion_spec.rb @ ruby_llm 2.2.3.

require "../../spec_helper"
require "../../support/mistral_provider"

private def protocol : MistralSpec::ChatCompletions
  MistralSpec.chat_completions
end

private CALL = JSON.parse(<<-JSON)
  {"id": "imagecall", "type": "function", "function": {"name": "generate_image", "arguments": "{}"},
   "metadata": {"tool_type": "image"}}
  JSON

private def messages(*, call : JSON::Any = CALL) : Array(JSON::Any)
  JSON.parse(<<-JSON).as_a
    [
      {"role": "assistant", "content": "", "tool_calls": [#{call.to_json}], "index": 0},
      {"role": "tool", "tool_call_id": "imagecall", "content": "{\\"url\\":\\"https://example.com/image.jpg\\"}",
       "index": 1},
      {"role": "assistant", "content": [
        {"type": "text", "text": "Your image."},
        {"type": "image_url", "image_url": "https://example.com/image.jpg"}
      ], "index": 2}
    ]
    JSON
end

private def body(messages : Array(JSON::Any), usage = {} of String => String) : JSON::Any
  MistralSpec.json({
    "model"   => JSON::Any.new("mistral-small-latest"),
    "choices" => MistralSpec.json([{"messages" => JSON::Any.new(messages), "finish_reason" => JSON::Any.new("stop")}]),
    "usage"   => MistralSpec.json(usage),
  })
end

private def parse(messages : Array(JSON::Any)) : CrystalLLM::Message
  protocol.parse_completion_body(body(messages), raw: nil).not_nil!
end

describe CrystalLLM::Protocols::Mistral::MultiCompletion do
  it "parses completed hosted tools and images without scheduling a local tool" do
    turn = messages
    message = parse(turn)

    message.content.should eq("Your image.")
    message.attachments.first.source.to_s.should eq("https://example.com/image.jpg")
    message.attachments.size.should eq(1)
    message.tool_call?.should be_false
    message.finish_reason.should eq("stop")
    message.model.should eq("mistral-small-latest")
    step = message.server_tool_calls.first
    step.name.should eq("generate_image")
    step.id.should eq("imagecall")
    step.type.should eq("tool")
    step.input.should eq("{}")
    message.raw_content.should eq(JSON::Any.new(turn))
    protocol.probe_render_messages([message]).should eq(turn.map(&.as_h.reject("index")))
  end

  it "renders a Conversations turn as a chat message instead of replaying its entries" do
    entries = JSON.parse(
      %([{"object": "entry", "type": "message.output", "id": "msg_test", "role": "assistant", "content": "Paris."}]))
    message = MistralSpec.assistant("Paris.", raw_content: entries)

    protocol.probe_render_messages([message])
      .should eq([CrystalLLM::Support::JSONValue.object(role: "assistant", content: "Paris.")])
  end

  it "blanks the arguments of a replayed call that were not a JSON object" do
    turn = JSON.parse(<<-JSON)
      [{"role": "assistant", "content": "", "tool_calls": [
        {"id": "call_1", "type": "function", "function": {"name": "lookup", "arguments": "{\\"a\\":"}},
        {"id": "call_2", "type": "function", "function": {"name": "lookup", "arguments": "{}"}}
      ]}]
      JSON
    call = CrystalLLM::ToolCall.new(id: "call_1", name: "lookup", malformed_arguments: %({"a":))
    message = MistralSpec.assistant(nil, raw_content: turn, tool_calls: [call])

    rendered = protocol.probe_render_messages([message])

    rendered.first["tool_calls"].as_a.map(&.["function"]["arguments"].as_s).should eq(["{}", "{}"])
    turn[0]["tool_calls"][0]["function"]["arguments"].should eq(%({"a":))
  end

  it "keeps an unanswered local function call separate from completed hosted calls" do
    turn = messages
    turn.last.as_h["tool_calls"] = JSON.parse(
      %([{"id": "localcall", "type": "function", "function": {"name": "calculate", "arguments": "{}"}}]))

    message = parse(turn)

    message.tool_calls.keys.should eq(["localcall"])
    message.tool_calls.values.first.remote?.should be_false
    message.tool_calls.values.first.name.should eq("calculate")
  end

  it "returns generated images when the assistant only links to the hosted tool result" do
    turn = messages
    turn.last.as_h["content"] = JSON::Any.new("Your image: https://example.com/image.jpg")

    message = parse(turn)

    message.attachments.map(&.source.to_s).should eq(["https://example.com/image.jpg"])
    message.content.should eq("Your image: https://example.com/image.jpg")
  end

  it "does not treat URLs from local tools as generated images" do
    turn = messages(call: JSON::Any.new(CALL.as_h.reject("metadata")))
    turn.last.as_h["content"] = JSON::Any.new("Here is a link.")

    parse(turn).attachments.should be_empty
  end

  it "refuses to execute an unfinished hosted call as a local tool" do
    expect_raises(CrystalLLM::Error, /unfinished hosted tool/) { parse([messages.first]) }
  end

  it "reads the usage and the thinking of a turn" do
    turn = JSON.parse(<<-JSON).as_a
      [{"role": "assistant", "content": [
        {"type": "thinking", "thinking": [{"type": "text", "text": "Hmm."}]},
        {"type": "text", "text": "Paris."}
      ]}]
      JSON
    usage = {"prompt_tokens" => MistralSpec.json(12), "completion_tokens" => MistralSpec.json(4),
             "prompt_tokens_details" => MistralSpec.json({"cached_tokens" => 2})}

    message = protocol.parse_completion_body(body(turn, usage), raw: nil).not_nil!

    message.thinking.not_nil!.text.should eq("Hmm.")
    message.tokens.input.should eq(10)
    message.tokens.output.should eq(4)
    message.tokens.cache_read.should eq(2)
  end

  it "renders only the hosted tools supported by Chat Completions without an invented request flag" do
    tools = CrystalLLM::Tools::ProviderTools.normalize([:image_generation], {mcp: {connector_id: "docs"}})

    payload = protocol.render([MistralSpec.user("Draw")], tools: MistralSpec.tools, temperature: nil,
      provider_tools: tools)

    payload["tools"].should eq(JSON.parse(%([{"type": "image_generation"}, {"type": "connector", "connector_id": "docs"}])))
    payload.has_key?("multi_completion").should be_false
    protocol.server_tool_aliases.not_nil!.keys.should eq(%w[image_generation mcp])
  end

  it "sums separate streamed completions and does not expose tool result text as assistant output" do
    turn = messages
    reply = MistralSpec.events(
      {id: "first", model: "mistral-small-latest",
       choices: [{delta: {index: 0, role: "assistant", tool_calls: [CALL.as_h.merge({"index" => JSON::Any.new(0_i64)})]},
                  finish_reason: "tool_calls"}],
       usage: {prompt_tokens: 10, completion_tokens: 2, total_tokens: 12}},
      {id: "first", model: "mistral-small-latest", choices: [{delta: turn[1]}]},
      {id: "second", model: "mistral-small-latest", choices: [{delta: turn[2], finish_reason: "stop"}],
       usage: {prompt_tokens: 20, completion_tokens: 3, total_tokens: 23}}
    )
    tools = CrystalLLM::Tools::ProviderTools.normalize([:image_generation])
    MistralSpec.with_server(reply) do |provider, requests|
      chunks = [] of CrystalLLM::Chunk
      message = provider.complete([MistralSpec.user("Draw")], tools: MistralSpec.tools, temperature: nil,
        model: MistralSpec.model, provider_tools: tools) { |chunk| chunks << chunk }

      requests.first.resource.should eq("/v1/chat/completions")
      chunks.compact_map(&.content).join.should eq("Your image.")
      message.content.should eq("Your image.")
      message.tokens.input.should eq(30)
      message.tokens.output.should eq(5)
      message.tool_call?.should be_false
      message.attachments.size.should eq(1)
      message.server_tool_calls.map(&.name).should eq(%w[generate_image])
      message.raw_content.not_nil!.as_a.map(&.["role"].as_s).should eq(%w[assistant tool assistant])
      message.raw_content.not_nil![1]["content"].should eq(%({"url":"https://example.com/image.jpg"}))
      chunks.last.finish_reason.should eq("stop")
      chunks.last.attachments.size.should eq(1)
    end
  end

  it "rejects a hosted tool stream that ends before completion" do
    reply = MistralSpec.events({id: "first", choices: [{delta: {index: 0, role: "assistant", content: "Dra"}}]})
    tools = CrystalLLM::Tools::ProviderTools.normalize([:image_generation])
    MistralSpec.with_server(reply) do |provider, _|
      expect_raises(CrystalLLM::Error, /tool stream ended before completion/) do
        provider.complete([MistralSpec.user("Draw")], tools: MistralSpec.tools, temperature: nil,
          model: MistralSpec.model, provider_tools: tools) { |_chunk| }
      end
    end
  end
end
