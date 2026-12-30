# ported from spec/ruby_llm/protocols/interactions/request_shapes_spec.rb @ ruby_llm 2.3.0.
# The conversation ruby_llm sends through a Chat is rendered here by the
# protocol, and refused by a local server.

require "../interactions_helper"

private def j(text : String) : JSON::Any
  InteractionsSpec.json(text)
end

private SECRET_IMAGE = Path[InteractionsSpec::FIXTURES, "ruby.png"]
private SECRET_DATA  = Base64.strict_encode(File.read(SECRET_IMAGE))[0, 32]
private REFUSAL      = %({"error": {"code": 400, "message": "Request contains an invalid argument.",
                                    "status": "INVALID_ARGUMENT"}})

# A conversation that carries a secret in every value.
private def secret_conversation : Array(CrystalLLM::Message)
  call = CrystalLLM::ToolCall.new(id: "secret-call-1", name: "lookup",
    arguments: j(%({"query": "secret argument"})).as_h, thought_signature: "secret-call-signature")
  [
    CrystalLLM::Message.new(role: "system", content: "secret instructions"),
    CrystalLLM::Message.new(role: "user", content: "secret question", attachments: [SECRET_IMAGE]),
    CrystalLLM::Message.new(role: "assistant", content: nil, tool_calls: {"secret-call-1" => call},
      model: InteractionsSpec::MODEL,
      thinking: CrystalLLM::Thinking.build(text: "secret thought", signature: "secret-signature")),
    CrystalLLM::Message.new(role: "tool", content: "secret result", tool_call_id: "secret-call-1"),
    CrystalLLM::Message.new(role: "assistant", content: "secret answer", model: InteractionsSpec::MODEL,
      thinking: CrystalLLM::Thinking.build(text: "secret plan", signature: "secret-signature")),
    CrystalLLM::Message.new(role: "user", content: "secret follow-up"),
  ]
end

# Everything a shape can print: its text, its Hash, and the inspection of
# the shape and everything in it.
private def everything_shown(shape : CrystalLLM::RequestShape) : String
  pieces = [shape.inspect] + shape.turns.map(&.inspect) + shape.instructions.map(&.inspect) +
           shape.turns.flat_map(&.parts).map(&.inspect) + shape.tool_rounds.map(&.inspect) +
           shape.problems.map(&.inspect)
  ([shape.to_s, shape.to_h.to_json] + pieces + shape.problems.map(&.to_s)).join("\n")
end

private def expect_no_secrets(shape : CrystalLLM::RequestShape) : Nil
  shown = everything_shown(shape)
  shown.should_not match(/secret|example\.com/i)
  shown.should_not contain(SECRET_DATA)
end

describe CrystalLLM::Protocols::Interactions::RequestShapes do
  it "describes a refused conversation without its contents" do
    shape = nil
    InteractionsSpec.with_server(REFUSAL, status: 400) do |base, _requests|
      protocol = InteractionsSpec.protocol(InteractionsSpec.provider(base))
      error = expect_raises(CrystalLLM::BadRequestError) do
        protocol.complete(secret_conversation, tools: InteractionsSpec.tools(InteractionsSpec::Lookup.new),
          temperature: nil)
      end
      shape = error.request_shape
    end
    shape = shape.not_nil!

    shape.to_s.should eq(<<-SHAPE)
      gemini, #{InteractionsSpec::MODEL}, model call 1 of the turn
      payload keys: model, input, stream, store, system_instruction, generation_config, tools
      instructions: text (19 chars)
      #0 user_input: text (15 chars), image/png (#{File.size(SECRET_IMAGE)} bytes)
      #1 function_call: call lookup (args 27 chars), signed
      #2 function_result: result lookup (13 chars)
      #3 model_output: text (13 chars)
      #4 user_input: text (16 chars)
      tools: lookup
      tool round at #1: 1 call, 1 result, paired
      no problems found
      SHAPE
    expect_no_secrets(shape)
  end

  it "describes replayed steps and linked media, and finds an unsigned step" do
    payload = j({
      system_instruction: "",
      input:              [
        {type: "user_input", content: [
          {type: "video", mime_type: "video/mp4", uri: "https://example.com/secret.mp4"},
          {type: "document", mime_type: "application/pdf", data: Base64.strict_encode("secret")},
        ]},
        {type: "thought", summary: [{type: "text", text: "secret"}], signature: "secret"},
        {type: "google_search_call", id: "search_1", arguments: {queries: ["secret"]}, signature: "secret"},
        {type: "google_search_result", call_id: "search_1", result: [] of String},
        {type: "function_call", id: "secret-call", name: "lookup", arguments: {} of String => String},
        {type: "function_result", call_id: "secret-call", result: [{type: "text", text: "secret"}]},
      ],
      tools:             [{type: "function", name: "lookup"}, {type: "google_search"}],
      generation_config: {thinking_level: "high", thinking_summaries: "auto"},
    }.to_json).as_h

    shape = InteractionsSpec.protocol.request_shape(payload).not_nil!

    lines = shape.to_s.lines
    ["instructions: text (0 chars)", "#0 user_input: video/mp4 (url), application/pdf (6 bytes)",
     "#1 thought: thinking (6 chars), signed", "#2 google_search_call: google_search_call, signed",
     "#5 function_result: result lookup (6 chars)",
     "thinking: thinking_level high, thinking_summaries auto"].each { |line| lines.should contain(line) }
    shape.problems.map(&.to_s).should eq(
      ["problem at #4, part 0: first call of a step in the current turn has no signature"])
    shape.tool_names.should eq(%w[lookup google_search])
    expect_no_secrets(shape)
  end

  it "describes the text, the media, and the other parts a step can hold" do
    payload = j(%({"input": [
      {"type": "user_input", "content": "secret"},
      {"type": "model_output", "content": [
        {"type": "image", "mime_type": "image/png", "data": "c2VjcmV0"},
        {"type": "audio", "mime_type": "audio/wav", "uri": "https://example.com/secret.wav"},
        {"type": "thought_trace", "text": "secret"}]},
      {"type": "function_result", "call_id": "unknown", "name": "lookup",
       "result": [{"type": "text", "text": "secret"}, {"type": "image", "mime_type": "image/png", "data": "c2VjcmV0"}]}
    ]})).as_h

    shape = InteractionsSpec.protocol.request_shape(payload).not_nil!

    shape.turns.map(&.role).should eq(%w[user_input model_output function_result])
    shape.turns[0].parts.map(&.kind).should eq(%w[text])
    shape.turns[1].parts.map(&.kind).should eq(%w[image audio other])
    shape.turns[1].parts.map(&.source).should eq(["inline", "url", nil])
    shape.turns[2].parts.map(&.kind).should eq(%w[tool_result image])
    expect_no_secrets(shape)
  end

  it "describes nothing in a request that holds no conversation" do
    InteractionsSpec.protocol.request_shape(j(%({"model": "gemini-3.7-flash", "input": "secret"})).as_h).should be_nil
  end
end
