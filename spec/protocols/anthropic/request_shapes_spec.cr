# ported from spec/ruby_llm/protocols/anthropic/request_shapes_spec.rb @ ruby_llm 2.3.0
#
# ruby_llm builds its first conversation through a Chat; here the same
# messages are rendered by the protocol.
require "../anthropic_helper"
require "base64"

private def protocol
  AnthropicSpec.protocol(model: AnthropicSpec.model("claude-haiku-4-5"))
end

private def shape_for(payload : String) : CrystalLLM::RequestShape
  protocol.request_shape(JSON.parse(payload).as_h).not_nil!
end

describe CrystalLLM::Protocols::Anthropic::RequestShapes do
  it "describes a conversation without its contents" do
    image = AnthropicSpec.fixture("ruby.png")
    call = CrystalLLM::ToolCall.new(id: "toolu_1", provider_call_id: "toolu_1", name: "lookup",
      arguments: {"query" => JSON::Any.new("secret question")})
    signed = ->(text : String) { CrystalLLM::Thinking.new(text: text, signature: "secret-signature") }
    messages = [
      AnthropicSpec.system("secret instructions"),
      AnthropicSpec.user("secret question", attachments: [image]),
      AnthropicSpec.claude_answer(signed.call("secret thought"), content: "", tool_calls: [call]),
      AnthropicSpec.tool_result("secret result", "toolu_1"),
      AnthropicSpec.claude_answer(signed.call("secret idea"), content: "secret answer"),
      AnthropicSpec.user("secret follow-up"),
    ]
    payload = protocol.render_payload(messages, tools: AnthropicSpec.tools(AnthropicSpec.tool("lookup")),
      temperature: nil, model: AnthropicSpec.model("claude-haiku-4-5"))

    shape = protocol.request_shape(payload).not_nil!

    shape.to_s.should eq(<<-SHAPE)
      anthropic, claude-haiku-4-5, model call 1 of the turn
      payload keys: model, messages, stream, max_tokens, tools, system
      instructions: text (19 chars)
      #0 user: text (15 chars), image/png (#{File.size(image)} bytes)
      #1 assistant: thinking (14 chars), signed, call lookup (args 27 chars)
      #2 user: result lookup (13 chars)
      #3 assistant: thinking (11 chars), signed, text (13 chars)
      #4 user: text (16 chars)
      tools: lookup
      tool round at #1: 1 call, 1 result, paired
      no problems found
      SHAPE
    shape.to_s.should_not contain("secret")
  end

  it "finds thinking without its signature, and a result that answers no call" do
    data = Base64.strict_encode("secret")
    shape = shape_for(%({
      "messages": [
        {"role": "user", "content": "secret"},
        {"role": "assistant", "content": [{"type": "thinking", "thinking": "secret"},
                                          {"type": "tool_use", "id": "toolu_secret", "name": "lookup", "input": {}}]},
        {"role": "user", "content": [
          {"type": "tool_result", "tool_use_id": "toolu_secret", "content": [{"type": "text", "text": "secret"},
            {"type": "image", "source": {"type": "base64", "media_type": "image/png", "data": #{data.to_json}}}]},
          {"type": "tool_result", "tool_use_id": "toolu_unknown", "content": "secret!"}]}],
      "thinking": {"type": "enabled", "budget_tokens": 2048}, "output_config": {"effort": "high"}}))

    shape.turns[2].to_s.should eq("#2 user: result lookup (6 chars), image/png (6 bytes), result (7 chars)")
    shape.problems.map(&.to_s).should eq([
      "problem at #1: 1 call but 2 results", "problem at #1, part 0: thinking part has no signature",
      "problem at #2, part 2: result answers no call in the request (call id toolu_unknown)",
    ])
    shape.thinking_settings.should eq(JSON.parse(%({"type": "enabled", "budget_tokens": 2048, "effort": "high"})).as_h)
  end

  it "describes redacted thinking, every document source, and provider tool blocks" do
    pdf = Base64.strict_encode("secret!")
    shape = shape_for(%({
      "system": "secret",
      "messages": [
        {"role": "user", "content": [
          {"type": "image", "source": {"type": "url", "url": "https://example.com/secret.png"}},
          {"type": "document", "source": {"type": "file", "file_id": "file_secret"}},
          {"type": "document", "source": {"type": "text", "media_type": "text/plain", "data": "secret"}},
          {"type": "document", "source": {"type": "base64", "media_type": "application/pdf", "data": #{pdf.to_json}}}]},
        {"role": "assistant", "content": [
          {"type": "redacted_thinking", "data": "secret"},
          {"type": "server_tool_use", "id": "srvtoolu_1", "name": "web_search", "input": {"query": "secret"}},
          {"type": "web_search_tool_result", "tool_use_id": "srvtoolu_1", "content": []}]},
        {"role": "user", "content": "secret"}],
      "tools": [{"name": "lookup", "input_schema": {}}, {"type": "web_search_20260318", "name": "web_search"},
                {"type": "mcp_toolset", "mcp_server_name": "docs"}]}))

    shape.turns.map(&.to_s).should eq([
      "#0 user: image (url), document (file), text/plain (6 chars), application/pdf (7 bytes)",
      "#1 assistant: thinking (no text), signed, server_tool_use, web_search_tool_result",
      "#2 user: text (6 chars)",
    ])
    shape.tool_names.should eq(%w[lookup web_search mcp_toolset])
    shape.problems.should be_empty
    shape.to_s.should_not contain("secret")
  end

  it "describes a document source it does not know by the size of its content, and nothing without messages" do
    shape = shape_for(%({"messages": [{"role": "user", "content": [
      {"type": "document", "source": {"type": "content", "content": "secret"}}]}]}))

    shape.turns.map(&.to_s).should eq(["#0 user: document (6 chars)"])
    protocol.request_shape(AnthropicSpec::Payload.new).should be_nil
  end

  # The Messages payload of spec/ruby_llm/protocol/request_shapes_spec.rb.
  it "describes what it can of a payload a request hook reshaped, and never raises" do
    payload = %({"messages": [null, "secret", {"role": [], "content": 5, "tool_calls": "secret",
                                             "reasoning_details": "secret"},
                 {"role": "tool", "content": [null, "secret", {"type": "image_url", "image_url": 5}]},
                 {"role": "user", "content": [null, "secret", {"type": 5, "source": "secret", "image_url": 5},
                                              {"type": "tool_result", "content": [null, 5]},
                                              {"type": "file_url", "file_url": 5}]}],
                 "system": 5, "tools": [null, "secret", {"function": "secret"}], "thinking": "secret",
                 "reasoning": 5})

    shape = protocol.parse_request_shape(JSON.parse(payload).as_h).not_nil!

    shape.turns.size.should eq(5)
    [shape.to_s, shape.to_h.to_json, shape.inspect].join.should_not contain("secret")
  end
end
