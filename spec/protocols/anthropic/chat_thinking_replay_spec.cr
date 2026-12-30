# ported from spec/ruby_llm/protocols/anthropic/chat_thinking_replay_spec.rb @ ruby_llm 2.3.0
require "../anthropic_helper"

private BLOCKS = [
  %({"type": "thinking", "thinking": "First.", "signature": "sig-one"}),
  %({"type": "redacted_thinking", "data": "encrypted"}),
  %({"type": "thinking", "thinking": "", "signature": "sig-two"}),
]

private SEARCH = %({"type": "server_tool_use", "id": "server-1", "name": "web_search", "input": {}})
private DONE   = %({"type": "text", "text": "Done."})

private def j(text : String) : JSON::Any
  AnthropicSpec.j(text)
end

private def list(blocks : Array(String)) : JSON::Any
  j("[#{blocks.join(", ")}]")
end

private def parse_message(protocol, blocks : Array(String)) : CrystalLLM::Message
  data = j(%({"model": "claude-haiku-4-5", "content": [#{blocks.join(", ")}], "usage": {}}))
  protocol.parse_completion_body(data, raw: nil).not_nil!
end

private def rendered_content(protocol, message : CrystalLLM::Message) : JSON::Any
  JSON.parse(protocol.render_message(message).to_json)["content"]
end

# The message a stream of *blocks* accumulates to.
private def stream_message(protocol, blocks : Array(String)) : CrystalLLM::Message
  events = [%({"type": "message_start", "message": {"model": "claude-haiku-4-5"}})]
  blocks.each_with_index do |text, index|
    block = j(text)
    thinking = block["type"] == "thinking"
    start = thinking ? %({"type": "thinking", "thinking": ""}) : text
    events << %({"type": "content_block_start", "index": #{index}, "content_block": #{start}})
    if thinking
      events << %({"type": "content_block_delta", "index": #{index},
                   "delta": {"type": "thinking_delta", "thinking": #{block["thinking"].to_json}}})
      events << %({"type": "content_block_delta", "index": #{index},
                   "delta": {"type": "signature_delta", "signature": #{block["signature"].to_json}}})
    end
    events << %({"type": "content_block_stop", "index": #{index}})
  end
  events << %({"type": "message_stop"})
  AnthropicSpec.accumulate(events, protocol)
end

describe CrystalLLM::Protocols::Anthropic::Chat do
  it "replays every signed and redacted block in order" do
    protocol = AnthropicSpec.protocol
    content = BLOCKS + [DONE]
    message = parse_message(protocol, content)

    rendered_content(protocol, message).should eq(list(content))
    message.thinking.not_nil!.text.should eq("First.")
    message.thinking.not_nil!.signature.should eq("sig-one")
  end

  it "keeps the complete thinking sequence before local tool calls" do
    protocol = AnthropicSpec.protocol
    content = BLOCKS + [%({"type": "tool_use", "id": "call-1", "name": "lookup", "input": {}})]

    rendered_content(protocol, parse_message(protocol, content)).should eq(list(content))
  end

  it "replays thinking assembled from multiple streamed blocks" do
    protocol = AnthropicSpec.protocol

    rendered_content(protocol, stream_message(protocol, BLOCKS)).should eq(list(BLOCKS))
  end

  describe "thinking between other blocks" do
    update = %({"type": "thinking", "thinking": "Paris is clear. Berlin next.", "signature": "sig-three"})
    paris = %({"type": "tool_use", "id": "call-1", "name": "lookup", "input": {"city": "Paris"}})
    berlin = %({"type": "tool_use", "id": "call-2", "name": "lookup", "input": {"city": "Berlin"}})
    checking = %({"type": "text", "text": "Checking."})

    it "replays a progress update between two tool calls where Claude wrote it" do
      protocol = AnthropicSpec.protocol
      content = [BLOCKS.first, paris, update, berlin]
      message = parse_message(protocol, content)

      rendered_content(protocol, message).should eq(list(content))
      message.tool_calls.keys.should eq(%w[call-1 call-2])
    end

    it "replays a progress update after text where Claude wrote it" do
      protocol = AnthropicSpec.protocol
      content = [BLOCKS.first, checking, update, paris]

      rendered_content(protocol, parse_message(protocol, content)).should eq(list(content))
    end

    it "replays a streamed progress update where Claude wrote it" do
      protocol = AnthropicSpec.protocol
      content = [BLOCKS.first, %({"type": "tool_use", "id": "call-1", "name": "lookup", "input": {}}), update,
                 %({"type": "tool_use", "id": "call-2", "name": "lookup", "input": {}})]

      rendered_content(protocol, stream_message(protocol, content)).should eq(list(content))
    end

    it "keeps no native blocks for a turn that thinks first" do
      protocol = AnthropicSpec.protocol
      content = BLOCKS + [checking, paris]

      parse_message(protocol, content).raw_content.should be_nil
      stream_message(protocol, content).raw_content.should be_nil
    end
  end

  describe "a cache boundary" do
    it "leaves a reply that holds only thinking unmarked" do
      protocol = AnthropicSpec.protocol
      message = parse_message(protocol, BLOCKS).cache_until_here

      rendered_content(protocol, message).should eq(list(BLOCKS))
    end

    it "marks the last block that is not thinking" do
      protocol = AnthropicSpec.protocol
      message = parse_message(protocol, [%({"type": "text", "text": "Checking."}), BLOCKS.first]).cache_until_here

      rendered_content(protocol, message).should eq(list([
        %({"type": "text", "text": "Checking.", "cache_control": {"type": "ephemeral"}}), BLOCKS.first,
      ]))
    end

    it "marks the tool call of a turn that thinks first" do
      protocol = AnthropicSpec.protocol
      call = %({"type": "tool_use", "id": "call-1", "name": "lookup", "input": {}})
      message = parse_message(protocol, BLOCKS + [call]).cache_until_here

      rendered_content(protocol, message).should eq(list(BLOCKS + [
        %({"type": "tool_use", "id": "call-1", "name": "lookup", "input": {}, "cache_control": {"type": "ephemeral"}}),
      ]))
    end
  end

  it "does not replay another protocol's native thinking blocks" do
    protocol = AnthropicSpec.protocol
    message = AnthropicSpec.assistant("Done.", raw_reasoning: j(%({"converse": [{"reasoningContent": {}}]})))

    rendered_content(protocol, message).should eq(list([DONE]))
  end

  it "clears the previous stream's thinking before a new response" do
    protocol = AnthropicSpec.protocol
    AnthropicSpec.chunk(%({"type": "content_block_start", "index": 0, "content_block": #{BLOCKS.first}}), protocol)
    AnthropicSpec.chunk(%({"type": "message_start"}), protocol)

    AnthropicSpec.chunk(%({"type": "message_stop"}), protocol).raw_reasoning.should be_nil
  end

  it "retains the thinking in the final segment of a paused server-tool turn" do
    protocol = AnthropicSpec.protocol
    first = [BLOCKS.first, SEARCH]
    last = BLOCKS[1..] + [DONE]

    message = protocol.merge_segments([parse_message(protocol, first), parse_message(protocol, last)])

    rendered_content(protocol, message).should eq(list(first + last))
  end

  it "joins the thinking of every segment of a paused server-tool turn" do
    protocol = AnthropicSpec.protocol
    first = [%({"type": "thinking", "thinking": "Search first. ", "signature": "sig-one"}), SEARCH]
    last = [%({"type": "thinking", "thinking": "Now answer.", "signature": "sig-two"}), DONE]

    message = protocol.merge_segments([parse_message(protocol, first), parse_message(protocol, last)])

    message.thinking.not_nil!.text.should eq("Search first. Now answer.")
    message.thinking.not_nil!.signature.should be_nil
    rendered_content(protocol, message).should eq(list(first + last))
  end

  it "keeps redacted-only thinking without text across paused segments" do
    protocol = AnthropicSpec.protocol
    first = [%({"type": "redacted_thinking", "data": "encrypted"}), SEARCH]

    message = protocol.merge_segments([parse_message(protocol, first), parse_message(protocol, [DONE])])

    message.thinking.not_nil!.text.should be_nil
    message.thinking.not_nil!.signature.should eq("encrypted")
  end

  it "merges the text, citations, tool calls, and usage of paused segments" do
    protocol = AnthropicSpec.protocol
    cited = %({"type": "text", "text": "Ruby.", "citations": [{"url": "https://example.com", "cited_text": "Ruby"}]})
    first = protocol.parse_completion_body(j(%({"model": "claude-haiku-4-5", "stop_reason": "pause_turn",
      "content": [#{SEARCH}, {"type": "text", "text": "Searching. "}],
      "usage": {"input_tokens": 10, "output_tokens": 2}})), raw: nil).not_nil!
    last = protocol.parse_completion_body(j(%({"model": "claude-haiku-4-5", "stop_reason": "tool_use",
      "content": [#{cited}, {"type": "tool_use", "id": "toolu_1", "name": "lookup", "input": {}}],
      "usage": {"input_tokens": 12, "output_tokens": 3}})), raw: nil).not_nil!

    message = protocol.merge_segments([first, last])

    message.content.should eq("Searching. Ruby.")
    {message.citations.first.start_index, message.citations.first.end_index}.should eq({11, 16})
    message.server_tool_calls.map(&.id).should eq(%w[server-1])
    message.tool_calls.keys.should eq(%w[toolu_1])
    {message.tokens.input, message.tokens.output}.should eq({22, 5})
    message.finish_reason.should eq("tool_calls")
    message.raw_content.not_nil!.as_a.map(&.["type"].as_s).should eq(%w[server_tool_use text text tool_use])
    protocol.merge_segments([first]).should be(first)
  end

  it "turns an unmapped finish reason into lower case" do
    AnthropicSpec.protocol.normalize_finish_reason("Refusal_Pending").should eq("refusal_pending")
  end
end
