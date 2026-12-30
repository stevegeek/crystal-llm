# ported from spec/ruby_llm/protocols/chat_completions/request_shapes_spec.rb @ ruby_llm 2.3.0.
# ruby_llm builds its first conversation through a Chat; here the same
# messages are rendered by the protocol. The Cohere, Mistral, and Perplexity
# examples belong with those providers.

require "../../spec_helper"
require "../../support/openai_provider"
require "base64"

private def protocol : CrystalLLM::Protocols::ChatCompletions
  OpenAISpec.chat_completions
end

private def shape_for(payload : String) : CrystalLLM::RequestShape
  protocol.request_shape(JSON.parse(payload).as_h).not_nil!
end

describe CrystalLLM::Protocols::ChatCompletions::RequestShapes do
  it "describes a conversation without its contents" do
    image = CrystalLLM::Attachment.new(Path["#{__DIR__}/../../fixtures/ruby.png"])
    call = CrystalLLM::ToolCall.new(id: "call_1", provider_call_id: "call_1", name: "lookup",
      arguments: {"query" => JSON::Any.new("secret question")}, thought_signature: "secret-signature")
    messages = [
      CrystalLLM::Message.new(role: "system", content: "secret instructions"),
      OpenAISpec.user("secret question", attachments: [image]),
      CrystalLLM::Message.new(role: "assistant", content: "", tool_calls: [call],
        thinking: CrystalLLM::Thinking.new(text: "secret thought", signature: "secret-signature")),
      CrystalLLM::Message.new(role: "tool", content: "secret result", tool_call_id: "call_1"),
      CrystalLLM::Message.new(role: "assistant", content: "secret answer",
        thinking: CrystalLLM::Thinking.new(text: "secret idea", signature: "secret-signature")),
      OpenAISpec.user("secret follow-up"),
    ]
    payload = protocol.render_payload(messages, tools: OpenAISpec.tools(OpenAISpec::Tool.new("lookup")),
      temperature: nil, model: OpenAISpec.model)

    shape = protocol.request_shape(payload).not_nil!

    shape.to_s.should eq(<<-SHAPE)
      openai, gpt-4o, model call 1 of the turn
      payload keys: model, messages, stream, tools
      #0 developer: text (19 chars)
      #1 user: text (15 chars), image/png (#{File.size(Path["#{__DIR__}/../../fixtures/ruby.png"])} bytes)
      #2 assistant: thinking (14 chars), signed, text (0 chars), call lookup (args 27 chars), signed
      #3 tool: result lookup (13 chars)
      #4 assistant: thinking (11 chars), signed, text (13 chars)
      #5 user: text (16 chars)
      tools: lookup
      tool round at #2: 1 call, 1 result, paired
      no problems found
      SHAPE
    shape.to_s.should_not contain("secret")
  end

  it "describes linked media, uploaded files, audio, reasoning details, and a result that answers no call" do
    pdf = "data:application/pdf;base64,#{Base64.strict_encode("secret")}"
    shape = shape_for(%({
      "messages": [
        {"role": "developer", "content": "secret"},
        {"role": "user", "content": [
          {"type": "image_url", "image_url": {"url": "https://example.com/secret.png"}},
          {"type": "file", "file": {"file_id": "file-secret"}},
          {"type": "file", "file": {"filename": "secret.pdf", "file_data": #{pdf.to_json}}},
          {"type": "input_audio", "input_audio": {"data": #{Base64.strict_encode("secret!!").to_json},
                                                  "format": "wav"}}]},
        {"role": "assistant", "content": null, "reasoning_details": [
          {"type": "reasoning.text", "text": "secret", "signature": "secret"},
          {"type": "reasoning.encrypted", "data": "secret"}],
         "tool_calls": [{"id": "secret-call", "type": "function", "function": {"name": "lookup", "arguments": "{}"}}]},
        {"role": "tool", "tool_call_id": "secret-call", "content": [{"type": "text", "text": "secret"}]},
        {"role": "tool", "tool_call_id": "call_unknown", "content": "secret!"}],
      "tools": [{"type": "function", "function": {"name": "lookup"}}, {"type": "web_search"}],
      "reasoning_effort": "high"}))

    shape.turns.map(&.to_s).should eq([
      "#0 developer: text (6 chars)",
      "#1 user: image (url), document (file), application/pdf (6 bytes), audio (8 bytes)",
      "#2 assistant: thinking (6 chars), signed, thinking (no text), signed, call lookup (args 2 chars)",
      "#3 tool: result lookup (6 chars)", "#4 tool: result (7 chars)",
    ])
    shape.problems.map(&.to_s).should eq([
      "problem at #2: 1 call but 2 results",
      "problem at #4, part 0: result answers no call in the request (call id call_unknown)",
    ])
    shape.thinking_settings.should eq({"reasoning_effort" => JSON::Any.new("high")})
    shape.tool_names.should eq(%w[lookup web_search])
  end

  it "describes the documents Mistral and Perplexity send by link or as data" do
    pdf = Base64.strict_encode("secret!")
    shape = shape_for(%({"messages": [{"role": "user", "content": [
      {"type": "document_url", "document_url": "data:application/pdf;base64,#{pdf}"},
      {"type": "document_url", "document_url": "https://example.com/secret.pdf"},
      {"type": "file_url", "file_url": {"url": "#{pdf}"}},
      {"type": "file_url", "file_url": {"url": "https://example.com/secret.pdf"}}]}]}))

    shape.turns.map(&.to_s)
      .should eq(["#0 user: application/pdf (7 bytes), document (url), document (7 bytes), document (url)"])
  end

  it "describes thinking content blocks, video links, and parts it does not know" do
    shape = shape_for(%({"messages": [
      {"role": "assistant", "reasoning_content": "secret", "reasoning_signature": "sig", "content": [
        {"type": "thinking", "thinking": [{"type": "text", "text": "secret"}], "signature": "sig"},
        {"type": "thinking", "thinking": "secret!"},
        {"type": "text", "text": "secret"}]},
      {"role": "user", "content": [
        {"type": "video_url", "video_url": {"url": "https://example.com/secret.mp4"}},
        {"type": "hologram"}]}],
      "reasoning": {"effort": "low", "note": "a long free-form secret that is not a setting value at all"},
      "thinking": {"type": "enabled", "budget_tokens": 1024}}))

    shape.turns.map(&.to_s).should eq([
      "#0 assistant: thinking (6 chars), signed, thinking (6 chars), signed, thinking (7 chars), text (6 chars)",
      "#1 user: video (url), hologram",
    ])
    shape.thinking_settings.should eq(JSON.parse(%({"effort": "low", "type": "enabled", "budget_tokens": 1024})).as_h)
  end

  it "has no shape for a payload without messages" do
    protocol.request_shape(JSON.parse(%({"input": "Hi"})).as_h).should be_nil
  end
end
