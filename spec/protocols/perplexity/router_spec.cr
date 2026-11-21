# ported from spec/ruby_llm/protocols/perplexity/router_spec.rb @ ruby_llm 2.2.3
#
# ruby_llm drives these through Chat; here the provider renders and
# completes with the Router protocol, against a local server. Running the
# tool between the two turns is Chat's part: the second turn is built here.
require "../../providers/perplexity_helper"

private ROUTER = "router_chat_completions"

private def j(text : String) : JSON::Any
  PerplexitySpec.json(text)
end

private def model : CrystalLLM::Model
  PerplexitySpec.model(PerplexitySpec::ROUTER_MODEL)
end

private def add_tool : Hash(String, CrystalLLM::Tool)
  OpenAISpec.tools(OpenAISpec::Tool.new("add", "Add two integers.",
    j(%({"type": "object", "properties": {"left": {"type": "integer"}, "right": {"type": "integer"}}})).as_h))
end

private def render(messages = [PerplexitySpec.user("Hello")], *, provider = PerplexitySpec.provider,
                   tools = CompatSpec.tools, **options) : JSON::Any
  JSON::Any.new(provider.render(messages, **options, tools: tools, temperature: nil, model: model,
    protocol: ROUTER))
end

private def completion(message = {role: "assistant", content: "4"}, finish_reason = "stop")
  {id: "reply", model: PerplexitySpec::ROUTER_MODEL, choices: [{index: 0, message: message, finish_reason: finish_reason}],
   usage: {prompt_tokens: 100, completion_tokens: 8,
           prompt_tokens_details: {cached_tokens: 30, cache_write_tokens: 20}}}
end

private def expect_router_usage(tokens : CrystalLLM::Tokens) : Nil
  tokens.input.should eq(50)
  tokens.output.should eq(8)
  tokens.cache_read.should eq(30)
  tokens.cache_write.should eq(20)
end

describe CrystalLLM::Protocols::Perplexity::Router do
  it "selects Router explicitly while preserving Sonar and configured gateway base paths" do
    CrystalLLM::Providers::Perplexity.default_protocol.should eq("chat_completions")
    PerplexitySpec.provider.router_url("chat/completions")
      .should eq("https://api.perplexity.ai/router/v1/chat/completions")
    ["https://gateway.test/perplexity", "https://gateway.test/perplexity/router/v1/"].each do |base|
      PerplexitySpec.provider(base).router_url("chat/completions")
        .should eq("https://gateway.test/perplexity/router/v1/chat/completions")
    end
    PerplexitySpec.router.completion_url.should eq("https://api.perplexity.ai/router/v1/chat/completions")
  end

  it "renders required and named tool choices, parallel controls, schema and cache boundaries" do
    instructions = CrystalLLM::Message.new(role: "system", content: "Use the documented arithmetic tools.")
      .cache_until_here
    messages = [instructions, PerplexitySpec.user("Add two and two.")]
    caching = {} of String => JSON::Any

    payload = render(messages, tools: add_tool, caching: caching, tool_prefs: json_hash(%({"choice": "required", "calls": "one"})))

    payload["tool_choice"].should eq("required")
    payload["parallel_tool_calls"].should eq(false)
    payload.as_h.has_key?("prompt_cache_options").should be_false
    payload["messages"][0]["content"].as_a.last["prompt_cache_breakpoint"].should eq(j(%({"mode": "explicit"})))
    named = render(messages, tools: add_tool, caching: caching, tool_prefs: json_hash(%({"choice": "add", "calls": "many"})))
    named["tool_choice"].should eq(j(%({"type": "function", "function": {"name": "add"}})))
    named["parallel_tool_calls"].should eq(true)
    schema = json_hash(%({"type": "object", "properties": {"answer": {"type": "integer"}}, "required": ["answer"]}))
    render(messages, tools: add_tool, schema: schema)["response_format"]["json_schema"]["strict"].should eq(true)
    uncached = render(messages, tools: add_tool, caching: false)
    uncached.as_h.has_key?("prompt_cache_options").should be_false
    uncached["messages"][0]["content"].should eq("Use the documented arithmetic tools.")
  end

  it "executes and replays local tool results with reasoning context and normalized cache usage" do
    call = {role: "assistant", content: nil, reasoning_content: "Add the values.",
            tool_calls: [{id: "call_add", type: "function", function: {name: "add", arguments: %({"left":2,"right":2})}}]}
    CompatSpec.with_server(FakeLLM.json(completion(call, "tool_calls")), FakeLLM.json(completion)) do |base, requests|
      provider = PerplexitySpec.provider(base)
      question = PerplexitySpec.user("Add two and two.")
      asked = provider.complete([question], tools: add_tool, temperature: nil, model: model, protocol: ROUTER)
      tool_call = asked.tool_calls.not_nil!.values.first
      result = CrystalLLM::Message.new(role: "tool", content: "4", tool_call_id: tool_call.id,
        provider_call_id: tool_call.provider_call_id)

      answer = provider.complete([question, asked, result], tools: add_tool, temperature: nil, model: model,
        protocol: ROUTER)

      requests.map(&.resource).uniq.should eq(["/router/v1/chat/completions"])
      tool_call.name.should eq("add")
      tool_call.arguments.should eq(json_hash(%({"left": 2, "right": 2})))
      answer.content.should eq("4")
      expect_router_usage(answer.tokens)
      replayed = CompatSpec.body(requests.last)["messages"].as_a
      replayed.any? { |message| message["role"] == "tool" && message["tool_call_id"]? == "call_add" && message["content"] == "4" }
        .should be_true
      replayed.any? { |message| message["role"] == "assistant" && message["reasoning_content"]? == "Add the values." }
        .should be_true
    end
  end

  it "streams Router-shaped deltas and final usage" do
    usage_event = JSON.parse(completion.to_json).as_h
    usage_event["choices"] = JSON::Any.new([] of JSON::Any)
    events = FakeLLM.stream({choices: [{index: 0, delta: {role: "assistant", content: "Hello"}}]},
      {choices: [{index: 0, delta: {} of String => String, finish_reason: "stop"}]}, usage_event)
    CompatSpec.with_server(events) do |base, requests|
      chunks = [] of CrystalLLM::Chunk
      result = PerplexitySpec.provider(base).complete([PerplexitySpec.user("Say hello.")], tools: CompatSpec.tools,
        temperature: nil, model: model, protocol: ROUTER) { |chunk| chunks << chunk }

      CompatSpec.body(requests.first)["stream_options"]["include_usage"].should eq(true)
      requests.size.should eq(1)
      chunks.compact_map(&.content).join.should eq("Hello")
      result.content.should eq("Hello")
      expect_router_usage(result.tokens)
    end
  end

  it "serializes WAV audio input while keeping Sonar audio unsupported" do
    wav = "RIFF\x24\x00\x00\x00WAVEfmt "
    audio = CrystalLLM::Attachment.new(IO::Memory.new(wav), filename: "ruby.wav")
    messages = [PerplexitySpec.user("Transcribe this audio.", attachments: [audio])]

    part = render(messages)["messages"].as_a.last["content"].as_a.last

    part["type"].should eq("input_audio")
    part["input_audio"]["format"].should eq("wav")
    Base64.decode_string(part["input_audio"]["data"].as_s).should eq(wav)
    expect_raises(CrystalLLM::UnsupportedAttachmentError) do
      PerplexitySpec.provider.render(messages, tools: CompatSpec.tools, temperature: nil,
        model: PerplexitySpec.model("sonar"), protocol: "chat_completions")
    end
  end

  it "leaves request controls and tool descriptions to Router" do
    undescribed = OpenAISpec.tools(OpenAISpec::Tool.new("undescribed"))

    payload = render(tools: undescribed, provider_options: json_hash(%({"seed": 1})))

    payload["seed"].should eq(1)
    payload["tools"][0]["function"]["name"].should eq("undescribed")
  end

  it "defaults schemas to strict without overriding an explicit choice" do
    schema = %({"name": "answer", "schema": {"type": "object", "properties": {}}})

    [{json_hash(schema), true}, {json_hash(schema).merge({"strict" => JSON::Any.new(false)}), false}].each do |given, strict|
      render(schema: given)["response_format"]["json_schema"]["strict"].should eq(strict)
    end
  end
end
