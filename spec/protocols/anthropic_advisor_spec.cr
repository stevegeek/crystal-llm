# ported from spec/ruby_llm/protocols/anthropic_advisor_spec.rb @ ruby_llm 2.3.0
#
# ruby_llm watches Usage.instrument for the entries of a stream whose block
# raised; here the instrumenter shows them.
require "./anthropic_helper"

private ADVISED = %({"type": "advisor_message", "model": "claude-opus-4-5", "input_tokens": 823, "output_tokens": 1612})

private ITERATIONS = %([
  {"type": "message", "input_tokens": 412, "cache_read_input_tokens": 0, "output_tokens": 89}, #{ADVISED},
  {"type": "message", "input_tokens": 1348, "cache_read_input_tokens": 412, "output_tokens": 442}])

private def usage(iterations : String = ITERATIONS) : String
  %({"input_tokens": 1760, "cache_read_input_tokens": 412, "cache_creation_input_tokens": 0,
     "output_tokens": 531, "iterations": #{iterations}})
end

private def body(iterations : String = ITERATIONS) : String
  %({"id": "m", "type": "message", "role": "assistant", "model": "claude-haiku-4-5", "usage": #{usage(iterations)},
     "content": [{"type": "text", "text": "hi"}], "stop_reason": "end_turn"})
end

private def stream : FakeLLM::Reply
  AnthropicSpec.sse([
    %({"type": "message_start", "message": {"model": "claude-haiku-4-5", "usage": {"input_tokens": 412, "output_tokens": 1}}}),
    %({"type": "content_block_start", "index": 0, "content_block": {"type": "text", "text": ""}}),
    %({"type": "content_block_delta", "index": 0, "delta": {"type": "text_delta", "text": "hi"}}),
    %({"type": "content_block_stop", "index": 0}),
    %({"type": "message_delta", "delta": {"stop_reason": "end_turn"}, "usage": #{usage}}),
    %({"type": "message_stop"}),
  ])
end

private def cost_of(model : String, tokens : CrystalLLM::Tokens) : Float64
  CrystalLLM.models.find(model, provider: "anthropic").cost_for(tokens).total.not_nil!.to_f
end

private def expect_separate_usage(chat : CrystalLLM::Chat, response : CrystalLLM::Message) : Nil
  expected = cost_of("claude-haiku-4-5", CrystalLLM::Tokens.new(input: 1760, output: 531, cache_read: 412)) +
             cost_of("claude-opus-4-5", CrystalLLM::Tokens.new(input: 823, output: 1612))
  entries = response.crystal_llm_usage_entries

  entries.map(&.model).should eq(["claude-opus-4-5", chat.model.id])
  entries.first.tokens.input.should eq(823)
  entries.first.tokens.output.should eq(1612)
  entries.last.tokens.input.should eq(1760)
  entries.last.tokens.output.should eq(531)
  entries.last.tokens.cache_read.should eq(412)
  response.cost.total.not_nil!.to_f.should be_close(expected, 1e-9)
  chat.cost.total.not_nil!.to_f.should be_close(expected, 1e-9)
  response.model_info.should eq(chat.model)
end

describe CrystalLLM::Protocols::Anthropic do
  it "prices advisor tokens with the model that ran them" do
    AnthropicSpec.with_chat(FakeLLM.json(body)) { |chat, _requests| expect_separate_usage(chat, chat.ask("x")) }
  end

  it "keeps the top-level counts when every iteration ran on the advisor" do
    AnthropicSpec.with_chat(FakeLLM.json(body("[#{ADVISED}]"))) do |chat, _requests|
      expect_separate_usage(chat, chat.ask("x"))
    end
  end

  it "prices advisor tokens of a streamed response with the model that ran them" do
    AnthropicSpec.with_chat(stream) do |chat, _requests|
      expect_separate_usage(chat, chat.ask("x") { |_chunk| })
    end
  end

  it "records advisor tokens when the stream block raises after the provider reported them" do
    AnthropicSpec.with_chat(stream) do |chat, _requests|
      instrumenter = CaptureInstrumenter.new
      CrystalLLM.config.instrumenter = instrumenter

      expect_raises(ArgumentError, "stop") do
        chat.ask("x") { |chunk| raise ArgumentError.new("stop") if chunk.finish_reason }
      end

      reported = instrumenter.events.select { |name, _| name == "usage.crystal_llm" }
      reported.map { |_, payload| payload["model"].to_s }.should contain("claude-opus-4-5")
    end
  end

  it "keeps advisor tokens in a batch result, which records one entry per request" do
    line = AnthropicSpec.j(%({"custom_id": "0", "result": {"type": "succeeded", "message": #{body}}}))

    message = AnthropicSpec.batch_protocol.batch_result(line).result.as(CrystalLLM::Message)

    message.tokens.input.should eq(412 + 823 + 1348)
    message.tokens.output.should eq(89 + 1612 + 442)
  end
end
