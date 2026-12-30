# ported from spec/ruby_llm/protocols/anthropic/block_binding_spec.rb @ ruby_llm 2.3.0
#
# ruby_llm renders through a Chat; here the protocol renders the same
# history. The Bedrock, Mantle, and Vertex AI examples are in the specs of
# those providers.
require "../anthropic_helper"

private alias BlockBinding = CrystalLLM::Protocols::Anthropic::BlockBinding

private def j(text : String) : JSON::Any
  AnthropicSpec.j(text)
end

private BOUND = %({"type": "adaptive", "block_binding": {"prefix_mismatch_behavior": "drop_block"}})

private def thought(model : String) : CrystalLLM::Message
  AnthropicSpec.assistant("Done", model: model,
    raw_reasoning: j(%({"anthropic": [{"type": "thinking", "thinking": "Hm", "signature": "signed"}]})),
    thinking: CrystalLLM::Thinking.build(text: "Hm", signature: "signed"))
end

private def history(model : String) : Array(CrystalLLM::Message)
  [AnthropicSpec.user("First"), thought(model), AnthropicSpec.user("Second")]
end

private def render(model_id : String, messages : Array(CrystalLLM::Message),
                   thinking : CrystalLLM::Thinking::Config? = nil) : JSON::Any
  model = AnthropicSpec.model(model_id)
  JSON::Any.new(AnthropicSpec.protocol(model: model).render(messages, tools: AnthropicSpec.tools, temperature: nil,
    thinking: thinking))
end

private REPLY = %({"content": [{"type": "thinking", "thinking": "Hm", "signature": "signed"},
  {"type": "text", "text": "Hi"}], "usage": {}})

describe CrystalLLM::Protocols::Anthropic::BlockBinding do
  it "binds the Claude 5.5 models and Fable 5.1" do
    %w[claude-opus-5-5 claude-sonnet-5-5 claude-haiku-5-5 claude-fable-5-1 us.anthropic.claude-opus-5-5].each do |id|
      BlockBinding.binds?(id).should be_true
    end
    %w[claude-opus-5-6 claude-sonnet-5-6 claude-fable-5-2 claude-mythos-5-2 claude-mythos-5-1].each do |id|
      BlockBinding.binds?(id).should be_true
    end
    BlockBinding.binds?("claude-opus-5").should be_false
    BlockBinding.binds?("claude-haiku-4-5").should be_false
    BlockBinding.binds?(nil).should be_false
  end

  it "adds the binding to adaptive thinking, or turns adaptive thinking on with it" do
    BlockBinding.apply(nil).should eq(j(BOUND).as_h)
    BlockBinding.apply(j(%({"type": "adaptive", "display": "summarized"})).as_h).should eq(j(%({"type": "adaptive",
      "display": "summarized", "block_binding": {"prefix_mismatch_behavior": "drop_block"}})).as_h)
  end

  it "keeps thinking off when the chat turned it off" do
    BlockBinding.apply(j(%({"type": "disabled"})).as_h).should be_nil
    BlockBinding.apply(j(%({"type": "enabled", "budget_tokens": 1024})).as_h).should be_nil
  end

  describe "on the Anthropic API" do
    it "drops stale blocks when a binding model replays thinking" do
      render("claude-opus-5-5", history("claude-opus-5-5"))["thinking"].should eq(j(BOUND))
    end

    it "binds the first request, before any thinking is in the history" do
      render("claude-opus-5-5", [AnthropicSpec.user("First")])["thinking"].should eq(j(BOUND))
    end

    it "keeps thinking the same once thinking enters the history" do
      first = render("claude-sonnet-5-5", [AnthropicSpec.user("First")])["thinking"]

      render("claude-sonnet-5-5", history("claude-sonnet-5-5"))["thinking"].should eq(first)
    end

    it "keeps an explicit effort beside the binding" do
      payload = render("claude-opus-5-5", [AnthropicSpec.user("First")],
        CrystalLLM::Thinking::Config.new(effort: :high))

      payload["thinking"].should eq(j(BOUND))
      payload["output_config"].should eq(j(%({"effort": "high"})))
    end

    it "keeps thinking off on Claude Sonnet 5.5" do
      payload = render("claude-sonnet-5-5", history("claude-sonnet-5-5"),
        CrystalLLM::Thinking::Config.new(enabled: false))

      payload["thinking"].should eq(j(%({"type": "between_tools"})))
    end

    it "leaves models that do not bind alone" do
      render("claude-haiku-4-5", history("claude-haiku-4-5")).as_h.has_key?("thinking").should be_false
    end

    it "keeps the binding and its beta when it counts tokens" do
      AnthropicSpec.with_server(FakeLLM.json(%({"input_tokens": 12}))) do |provider, requests|
        provider.count_tokens(history("claude-opus-5-5"), model: AnthropicSpec.model("claude-opus-5-5")).should eq(12)

        requests.first.resource.should eq("/v1/messages/count_tokens")
        requests.first.headers["anthropic-beta"].should eq(BlockBinding::BETA)
        JSON.parse(requests.first.body)["thinking"].should eq(j(BOUND))
      end
    end

    it "sends no beta without the binding" do
      AnthropicSpec.with_server(FakeLLM.json(REPLY)) do |provider, requests|
        provider.complete([AnthropicSpec.user("Hello")], tools: AnthropicSpec.tools, temperature: nil,
          model: AnthropicSpec.model("claude-haiku-4-5"))

        requests.first.headers.has_key?("anthropic-beta").should be_false
      end
    end

    it "sends the same beta before and after thinking enters the history" do
      AnthropicSpec.with_server(FakeLLM.json(REPLY)) do |provider, requests|
        model = AnthropicSpec.model("claude-opus-5-5")
        messages = [AnthropicSpec.user("Hello")]
        messages << provider.complete(messages, tools: AnthropicSpec.tools, temperature: nil, model: model)
        messages << AnthropicSpec.user("Again")
        provider.complete(messages, tools: AnthropicSpec.tools, temperature: nil, model: model)

        requests.map(&.headers["anthropic-beta"]).should eq([BlockBinding::BETA, BlockBinding::BETA])
        JSON.parse(requests.last.body)["messages"][1]["content"][0]["type"].should eq("thinking")
      end
    end

    it "lets a host that takes no binding beta leave it out" do
      CrystalLLM::Protocols::Anthropic.new(AnthropicSpec.provider).thinking_block_binding?.should be_true
    end
  end
end
