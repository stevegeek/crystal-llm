# ported from spec/ruby_llm/protocols/responses/request_shapes_spec.rb @ ruby_llm 2.2.3
#
# The conversation ruby_llm sends through a Chat is rendered here by the
# protocol, and refused by a local server.
require "../responses_helper"

private def j(text : String) : JSON::Any
  ResponsesSpec.json(text)
end

private SECRET_IMAGE = Path[ResponsesSpec::FIXTURES, "ruby.png"]
private SECRET_DATA  = Base64.strict_encode(File.read(SECRET_IMAGE))[0, 32]
private REFUSAL      = %({"error": {"code": 400, "message": "Request contains an invalid argument.",
                                    "status": "INVALID_ARGUMENT"}})

# A conversation that carries a secret in every value.
private def secret_conversation : Array(CrystalLLM::Message)
  entry = CrystalLLM::Accounting::Usage::Entry.new(operation: "chat", provider: "openai", model: "gpt-5.6-luna",
    status: "succeeded")
  call = CrystalLLM::ToolCall.new(id: "secret-call-1", name: "lookup",
    arguments: j(%({"query": "secret argument"})).as_h, thought_signature: "secret-call-signature")
  [
    CrystalLLM::Message.new(role: "system", content: "secret instructions"),
    CrystalLLM::Message.new(role: "user", content: "secret question", attachments: [SECRET_IMAGE]),
    CrystalLLM::Message.new(role: "assistant", content: nil, tool_calls: {"secret-call-1" => call},
      usage_entries: [entry], model: "gpt-5.6-luna",
      thinking: CrystalLLM::Thinking.build(text: "secret thought", signature: "secret-signature")),
    CrystalLLM::Message.new(role: "tool", content: "secret result", tool_call_id: "secret-call-1"),
    CrystalLLM::Message.new(role: "assistant", content: "secret answer", usage_entries: [entry],
      model: "gpt-5.6-luna",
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

describe CrystalLLM::Protocols::Responses::RequestShapes do
  it "describes a refused conversation without its contents" do
    shape = nil
    ResponsesSpec.with_server(REFUSAL, status: 400) do |base, _requests|
      protocol = ResponsesSpec.protocol(ResponsesSpec.openai(base))
      error = expect_raises(CrystalLLM::BadRequestError) do
        protocol.complete(secret_conversation, tools: ResponsesSpec.tools(ResponsesSpec.tool("lookup")),
          temperature: nil)
      end
      shape = error.request_shape
    end
    shape = shape.not_nil!

    shape.to_s.should eq(<<-SHAPE)
      openai, gpt-5.6-luna, model call 1 of the turn
      payload keys: model, input, instructions, stream, store, include, tools
      instructions: text (19 chars)
      #0 user: text (15 chars), image/png (#{File.size(SECRET_IMAGE)} bytes)
      #1 reasoning: thinking (14 chars), signed
      #2 function_call: call lookup (args 27 chars)
      #3 function_call_output: result lookup (13 chars)
      #4 reasoning: thinking (11 chars), signed
      #5 assistant: text (13 chars)
      #6 user: text (16 chars)
      tools: lookup
      tool round at #1: 1 call, 1 result, paired
      no problems found
      SHAPE
    shown = everything_shown(shape)
    shown.should_not match(/secret|example\.com/i)
    shown.should_not contain(SECRET_DATA)
  end

  it "describes replayed output items, every file input, and outputs that answer no call" do
    image = "data:image/png;base64,#{Base64.strict_encode("secret")}"
    payload = j({
      input: [
        {role: "user", content: [
          {type: "input_image", file_id: "file-secret"},
          {type: "input_file", file_url: "https://example.com/secret.pdf"},
          {type: "input_file", filename: "secret.pdf",
           file_data: "data:application/pdf;base64,#{Base64.strict_encode("secret")}"},
        ]},
        {type: "reasoning", summary: [] of String, encrypted_content: "secret"},
        {type: "web_search_call", id: "ws_1", status: "completed", action: {query: "secret"}},
        {type: "function_call", call_id: "secret-call", name: "lookup", arguments: "{}"},
        {type: "function_call_output", call_id: "secret-call",
         output: [{type: "input_text", text: "secret"}, {type: "input_image", image_url: image}]},
        {type: "function_call_output", call_id: "call_unknown", output: "secret"},
        {type: "message", role: "assistant", content: [{type: "output_text", text: "secret",
                                                        annotations: [] of String}]},
      ],
      tools:     [{type: "function", name: "lookup"}, {type: "web_search"}],
      reasoning: {effort: "medium", summary: "auto"},
    }.to_json).as_h

    shape = ResponsesSpec.protocol.request_shape(payload).not_nil!

    shape.turns.map(&.to_s).should eq(
      ["#0 user: image (file), document (url), application/pdf (6 bytes)",
       "#1 reasoning: thinking (no text), signed",
       "#2 web_search_call: web_search_call", "#3 function_call: call lookup (args 2 chars)",
       "#4 function_call_output: result lookup (6 chars), image/png (6 bytes)",
       "#5 function_call_output: result (6 chars)", "#6 assistant: text (6 chars)"])
    shape.problems.map(&.to_s).should eq(
      ["problem at #1: 1 call but 2 results",
       "problem at #5, part 0: result answers no call in the request (call id call_unknown)"])
    shape.thinking_settings.should eq(j(%({"effort": "medium", "summary": "auto"})).as_h)
    shape.tool_names.should eq(%w[lookup web_search])
  end

  it "describes the other parts an input item can hold" do
    payload = j(%({"input": [
      {"role": "developer", "content": "secret"},
      {"type": "message", "role": "user", "content": [
        {"type": "input_image", "image_url": "https://example.com/secret.png"},
        {"type": "input_audio", "input_audio": {"data": "c2VjcmV0", "format": "wav"}},
        {"type": "input_video", "video_url": "https://example.com/secret.mp4"}]},
      {"type": "mcp_approval_response", "approval_request_id": "secret", "approve": true}
    ]})).as_h

    shape = ResponsesSpec.protocol.request_shape(payload).not_nil!

    shape.turns.map(&.role).should eq(%w[developer user mcp_approval_response])
    shape.turns[1].parts.map(&.kind).should eq(%w[image audio other])
    shape.turns[1].parts.map(&.source).should eq(["url", "inline", nil])
    shape.turns[2].parts.map(&.kind).should eq(%w[other])
  end

  it "describes nothing in a request that holds no conversation" do
    ResponsesSpec.protocol.request_shape(j(%({"model": "gpt-5.6-luna", "input": "secret"})).as_h).should be_nil
  end
end
