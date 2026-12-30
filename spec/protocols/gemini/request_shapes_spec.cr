# ported from spec/ruby_llm/protocols/gemini/request_shapes_spec.rb @ ruby_llm 2.3.0.
#
# The conversation ruby_llm sends through a Chat is rendered here by the
# protocol, and refused by a local server. The examples marked as additions
# cover what the upstream ones leave out.
require "../../spec_helper"
require "../../support/gemini_provider"

private MODEL          = "gemini-2.5-flash"
private GEMINI_3_MODEL = "gemini-3.1-pro-preview"
private SECRET_IMAGE   = Path[__DIR__, "../../fixtures/ruby.png"].normalize
private SECRET_DATA    = Base64.strict_encode(File.read(SECRET_IMAGE))[0, 32]
private REFUSAL        = FakeLLM.json(
  {error: {code: 400, message: "Request contains an invalid argument.", status: "INVALID_ARGUMENT"}}, status: 400)

private def j(value) : Hash(String, JSON::Any)
  CrystalLLM::Support::JSONValue.any(value).as_h
end

private def lookup_tool : CrystalLLM::Tool
  GeminiSpec::Tool.new("lookup", "Looks things up",
    j({type: "object", properties: {query: {type: "string", description: "What to look up"}}, required: ["query"]}))
end

# A conversation that carries a secret in every value.
private def secret_conversation : Array(CrystalLLM::Message)
  entry = CrystalLLM::Accounting::Usage::Entry.new(operation: "chat", provider: "gemini", model: MODEL,
    status: "succeeded")
  call = CrystalLLM::ToolCall.new(id: "secret-call-1", name: "lookup", arguments: j({query: "secret argument"}),
    thought_signature: "secret-call-signature")
  [
    CrystalLLM::Message.new(role: "system", content: "secret instructions"),
    CrystalLLM::Message.new(role: "user", content: "secret question", attachments: [SECRET_IMAGE]),
    CrystalLLM::Message.new(role: "assistant", content: nil, tool_calls: {"secret-call-1" => call},
      usage_entries: [entry], model: MODEL,
      thinking: CrystalLLM::Thinking.build(text: "secret thought", signature: "secret-signature")),
    CrystalLLM::Message.new(role: "tool", content: "secret result", tool_call_id: "secret-call-1"),
    CrystalLLM::Message.new(role: "assistant", content: "secret answer", usage_entries: [entry], model: MODEL,
      thinking: CrystalLLM::Thinking.build(text: "secret plan", signature: "secret-signature")),
    CrystalLLM::Message.new(role: "user", content: "secret follow-up"),
  ]
end

# The shape of the request the server refuses.
private def refused_request_shape(messages : Array(CrystalLLM::Message), *, model : String = MODEL,
                                  tools = GeminiSpec.tools) : CrystalLLM::RequestShape
  shape = nil
  GeminiSpec.with_server(REFUSAL) do |provider, _requests|
    error = expect_raises(CrystalLLM::BadRequestError) do
      provider.complete(messages, tools: tools, temperature: nil, model: GeminiSpec.model(model))
    end
    shape = error.request_shape
  end
  shape.not_nil!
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

describe CrystalLLM::Protocols::Gemini::RequestShapes do
  it "describes a refused conversation without its contents" do
    shape = refused_request_shape(secret_conversation, tools: GeminiSpec.tools(lookup_tool))

    shape.to_s.should eq(<<-SHAPE)
      gemini, #{MODEL}, model call 1 of the turn
      payload keys: contents, generationConfig, systemInstruction, tools
      instructions: text (19 chars)
      #0 user: text (15 chars), image/png (#{File.size(SECRET_IMAGE)} bytes)
      #1 model: call lookup (args 27 chars), signed
      #2 user: result lookup (13 chars)
      #3 model: thinking (11 chars), text (13 chars), signed
      #4 user: text (16 chars)
      tools: lookup
      tool round at #1: 1 call, 1 result, paired
      no problems found
      SHAPE
    expect_no_secrets(shape)
  end

  it "finds a thought part that carries only a signature, which Gemini refuses" do
    payload = j({
      contents: [
        {role: "user", parts: [{text: "secret"}]},
        {role: "model", parts: [{thought: true, thoughtSignature: "secret"}, {text: "secret"}]},
        {role: "user", parts: [{text: "secret"}]},
      ],
      generationConfig: {thinkingConfig: {includeThoughts: true, thinkingBudget: -1}},
    })

    shape = GeminiSpec.protocol.request_shape(payload).not_nil!

    shape.turns[1].to_s.should eq("#1 model: thinking (no text), signed, text (6 chars)")
    shape.problems.map(&.to_s).should eq(["problem at #1, part 0: thinking part carries no data"])
    shape.thinking_settings.should eq(j({includeThoughts: true, thinkingBudget: -1}))
    expect_no_secrets(shape)
  end

  it "finds unsigned steps and function responses that do not answer their calls" do
    payload = j({
      contents: [
        {role: "user", parts: [{text: "secret"}]},
        {role: "model", parts: [{functionCall: {name: "lookup", args: {} of String => String}},
                                {functionCall: {name: "fetch", args: {} of String => String}}]},
        {role: "user", parts: [{functionResponse: {name: "lookup", response: {content: "secret"}}}]},
      ],
    })

    shape = GeminiSpec.protocol.request_shape(payload).not_nil!

    shape.step.should eq(2)
    shape.problems.map(&.to_s).should eq(
      ["problem at #1: 2 calls but 1 result",
       "problem at #1, part 0: first call of a step in the current turn has no signature"])
  end

  it "follows a tool result with the media Gemini 3 sends beside it" do
    call = CrystalLLM::ToolCall.new(id: "secret-call", name: "lookup")
    messages = [
      CrystalLLM::Message.new(role: "user", content: "secret"),
      CrystalLLM::Message.new(role: "assistant", content: nil, tool_calls: {"secret-call" => call}),
      CrystalLLM::Message.new(role: "tool", content: "secret result", tool_call_id: "secret-call",
        attachments: [SECRET_IMAGE]),
    ]

    shape = refused_request_shape(messages, model: GEMINI_3_MODEL)

    shape.turns.last.to_s.should eq("#2 user: result lookup (13 chars), image/png (#{File.size(SECRET_IMAGE)} bytes)")
    shape.step.should eq(2)
    shape.problems.should be_empty
    expect_no_secrets(shape)
  end

  it "describes parts a model returned in camel case, and the request a token count wraps" do
    audio = {inlineData: {mimeType: "audio/wav", data: Base64.strict_encode("secret")}}
    pdf = {fileData: {mimeType: "application/pdf", fileUri: "https://example.com/secret"}}
    payload = j({
      generateContentRequest: {
        contents: [
          {role: "user", parts: [j(audio), j(pdf)]},
          {role: "model", parts: [j({executableCode: {code: %(print("secret"))}}), j({thoughtSignature: "secret"})]},
        ],
        tools: [j({functionDeclarations: [{name: "lookup"}]}), j({google_search: {} of String => String})],
      },
    })

    shape = GeminiSpec.protocol.request_shape(payload).not_nil!

    shape.turns.map(&.to_s).should eq(["#0 user: audio/wav (6 bytes), application/pdf (file)",
                                       "#1 model: executableCode, part of no known kind, signed"])
    shape.payload_keys.should eq(%w[generateContentRequest])
    shape.tool_names.should eq(%w[lookup google_search])
    shape.problems.map(&.to_s).should eq(["problem at #1, part 1: part carries no data"])
    expect_no_secrets(shape)
  end

  it "describes nothing in a request that holds no conversation" do
    protocol = GeminiSpec.protocol

    protocol.request_shape(j({requests: [{content: {parts: [{text: "secret"}]}}]})).should be_nil
    protocol.request_shape(j({contents: "secret"})).should be_nil
  end

  # Addition: the parts CrystalLLM renders are written in snake case.
  it "describes parts and settings written in snake case" do
    payload = j({
      system_instruction: {parts: [{text: "secret"}]},
      contents:           [
        {role: "user", parts: [
          j({inline_data:      {mime_type: "image/png", data: Base64.strict_encode("secret")},
             media_resolution: {level: "MEDIA_RESOLUTION_HIGH"}}),
          j({file_data: {mime_type: "video/mp4", file_uri: "https://example.com/secret"}}),
        ]},
        {role: "model", parts: [
          j({thought: true, text: "secret"}),
          j({function_call: {name: "lookup", args: {query: "secret"}, id: "secret-id"}, thought_signature: "secret"}),
        ]},
        {role: "user", parts: [
          {function_response: {name: "lookup", response: {name: "lookup", content: [{text: "secret"}]},
                               parts: [{inline_data: {mime_type: "image/png", data: Base64.strict_encode("secret")}}]}},
        ]},
        {role: "model", parts: [j({media_resolution: {level: "secret"}}), j({thought: true})]},
      ],
      generation_config: {thinking_config: {thinking_level: "high", include_thoughts: false, secret: "secret"}},
    })

    shape = GeminiSpec.protocol.request_shape(payload).not_nil!

    shape.turns.map(&.to_s).should eq(
      ["#0 user: image/png (6 bytes), video/mp4 (file)",
       "#1 model: thinking (6 chars), call lookup (args 18 chars), signed",
       "#2 user: result lookup (6 chars), image/png (6 bytes)",
       "#3 model: part of no known kind, thinking (no text)"])
    shape.instructions.map(&.to_s).should eq(["text (6 chars)"])
    shape.thinking_settings.should eq(j({include_thoughts: false, thinking_level: "high"}))
    shape.problems.map(&.to_s).should eq(["problem at #3, part 0: part carries no data",
                                          "problem at #3, part 1: thinking part carries no data"])
    expect_no_secrets(shape)
  end

  # Addition: the result of a function no part of ruby_llm rendered.
  it "describes a function response that is not wrapped in content parts" do
    payload = j({contents: [
      {role: "model", parts: [{functionCall: {name: "lookup", args: {} of String => String},
                               thoughtSignature: "secret"}]},
      {role: "user", parts: [{functionResponse: {name: "lookup", response: {output: "secret"}}}]},
    ]})

    shape = GeminiSpec.protocol.request_shape(payload).not_nil!

    shape.turns.last.parts.map(&.kind).should eq(%w[tool_result])
    shape.turns.last.parts.first.name.should eq("lookup")
    shape.problems.should be_empty
    expect_no_secrets(shape)
  end

  # Addition: a refused token count is described through the request it wraps.
  it "describes a refused token count" do
    shape = nil
    GeminiSpec.with_server(REFUSAL) do |provider, requests|
      error = expect_raises(CrystalLLM::BadRequestError) do
        provider.count_tokens(secret_conversation, model: GeminiSpec.model(MODEL),
          tools: GeminiSpec.tools(lookup_tool))
      end
      shape = error.request_shape
      requests.first.resource.should eq("/v1beta/models/#{MODEL}:countTokens")
    end
    shape = shape.not_nil!

    shape.payload_keys.should eq(%w[generateContentRequest])
    shape.turns.map(&.role).should eq(%w[user model user model user])
    shape.instructions.map(&.to_s).should eq(["text (19 chars)"])
    shape.tool_names.should eq(%w[lookup])
    shape.problems.should be_empty
    expect_no_secrets(shape)
  end
end
