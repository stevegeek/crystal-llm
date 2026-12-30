# ported from spec/ruby_llm/protocols/anthropic_compaction_spec.rb @ ruby_llm 2.3.0
require "./anthropic_helper"

private def j(text : String) : JSON::Any
  AnthropicSpec.j(text)
end

private COMPACTION = %({"type": "compaction", "content": "Summary of the conversation: earlier turns summarized."})
private BODY       = %({"content": [#{COMPACTION}, {"type": "text", "text": "The answer is 42."}],
  "stop_reason": "end_turn", "model": "claude-sonnet-4-6", "usage": {}})

# Verified live upstream: the top-level counts cover the final iteration
# only, so a turn that compacted 99K tokens reports 187 there and the real
# bill in usage.iterations.
private def usage(first : String = "{}", second : String = "{}") : JSON::Any
  usage = j(%({"input_tokens": 187, "output_tokens": 85, "cache_creation_input_tokens": 0,
    "cache_read_input_tokens": 0, "iterations": [
      {"input_tokens": 99207, "output_tokens": 125, "cache_read_input_tokens": 0,
       "cache_creation_input_tokens": 0, "type": "compaction"},
      {"input_tokens": 187, "output_tokens": 85, "cache_read_input_tokens": 0,
       "cache_creation_input_tokens": 0, "type": "message"}]}))
  usage["iterations"][0].as_h.merge!(j(first).as_h)
  usage["iterations"][1].as_h.merge!(j(second).as_h)
  usage
end

private def parse_usage(usage : JSON::Any) : CrystalLLM::Tokens
  body = %({"content": [{"type": "text", "text": "Hi."}], "usage": #{usage.to_json}})
  AnthropicSpec.protocol.parse_completion_body(j(body), raw: nil).not_nil!.tokens
end

describe CrystalLLM::Protocols::Anthropic do
  describe "compaction blocks" do
    it "surfaces compaction blocks and keeps raw content for replay" do
      message = AnthropicSpec.protocol.parse_completion_body(j(BODY), raw: nil).not_nil!

      compaction = message.server_tool_calls.find! { |call| call.type == "compaction" }
      compaction.result.should eq("Summary of the conversation: earlier turns summarized.")
      message.content.should eq("The answer is 42.")
      message.raw_content.not_nil![0]["type"].should eq("compaction")
    end

    it "replays the compaction block verbatim in later turns" do
      protocol = AnthropicSpec.protocol
      message = protocol.parse_completion_body(j(BODY), raw: nil).not_nil!

      protocol.render_message(message)["content"].as_a.first.should eq(j(COMPACTION))
    end

    it "accumulates streamed compaction deltas into the reconstructed block" do
      protocol = AnthropicSpec.protocol
      [%({"type": "content_block_start", "index": 0, "content_block": {"type": "compaction"}}),
       %({"type": "content_block_delta", "index": 0, "delta": {"type": "compaction_delta", "content": "Summary of "}}),
       %({"type": "content_block_delta", "index": 0,
          "delta": {"type": "compaction_delta", "content": "the conversation."}}),
       %({"type": "content_block_stop", "index": 0})].each { |event| AnthropicSpec.chunk(event, protocol) }
      chunk = AnthropicSpec.chunk(%({"type": "message_stop"}), protocol)

      compaction = chunk.server_tool_calls.find! { |call| call.type == "compaction" }
      compaction.result.should eq("Summary of the conversation.")
      chunk.raw_content.not_nil![0]["content"].should eq("Summary of the conversation.")
    end
  end

  describe "usage on a compacted turn" do
    it "bills every iteration, not just the final one" do
      tokens = parse_usage(usage)

      tokens.input.should eq(99_394)
      tokens.output.should eq(210)
    end

    it "sums cache tokens across iterations" do
      tokens = parse_usage(usage(%({"cache_read_input_tokens": 1000}), %({"cache_creation_input_tokens": 20})))

      tokens.cache_read.should eq(1_000)
      tokens.cache_write.should eq(20)
    end

    it "sums cache write lifetimes across iterations" do
      tokens = parse_usage(usage(
        %({"cache_creation": {"ephemeral_5m_input_tokens": 0, "ephemeral_1h_input_tokens": 30}}),
        %({"cache_creation": {"ephemeral_5m_input_tokens": 5, "ephemeral_1h_input_tokens": 10}})))

      tokens.cache_write_by_ttl.should eq({"5m" => 5, "1h" => 40})
    end

    it "reads the top-level counts when the response lists no iterations" do
      given = usage.as_h.reject("iterations")

      tokens = parse_usage(JSON::Any.new(given))

      tokens.input.should eq(187)
      tokens.output.should eq(85)
    end

    it "sums iterations reported mid-stream" do
      chunk = AnthropicSpec.chunk(%({"type": "message_delta", "usage": #{usage.to_json}}), AnthropicSpec.protocol)

      chunk.tokens.output.should eq(210)
    end
  end

  describe "asking for compaction" do
    it "sends the compaction edit and its beta with the request" do
      AnthropicSpec.with_server(FakeLLM.json(BODY)) do |provider, requests|
        message = provider.complete([AnthropicSpec.user("Hello")], tools: AnthropicSpec.tools, temperature: nil,
          model: AnthropicSpec.model, compaction: j(%({"at": 150000})).as_h, headers: {"Anthropic-Beta" => "mine"})

        requests.first.headers["anthropic-beta"].should eq("mine,compact-2026-01-12")
        JSON.parse(requests.first.body)["context_management"].should eq(j(%({"edits": [
          {"type": "compact_20260112", "trigger": {"type": "input_tokens", "value": 150000}}]})))
        message.server_tool_calls.map(&.type).should eq(%w[compaction])
      end
    end

    it "has no manual compaction request" do
      expect_raises(CrystalLLM::Error, "Anthropic doesn't support manual compaction") do
        AnthropicSpec.provider.compact([AnthropicSpec.user("Hello")], model: AnthropicSpec.model)
      end
    end
  end
end
