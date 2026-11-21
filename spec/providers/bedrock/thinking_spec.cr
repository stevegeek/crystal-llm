# ported from the Bedrock examples of spec/ruby_llm/protocols/anthropic/block_binding_spec.rb and
# spec/ruby_llm/thinking/controls_spec.rb, and from spec/ruby_llm/chat_bedrock_thinking_spec.rb @ ruby_llm 2.2.3
#
# ruby_llm builds these requests with a chat; here the provider renders and
# sends them as a chat would. chat_bedrock_thinking_spec is a live example
# upstream; its request runs against a local server.
require "../../spec_helper"
require "../../support/bedrock_provider"

private BETA = CrystalLLM::Protocols::Anthropic::BlockBinding::BETA

private def j(text : String) : JSON::Any
  BedrockSpec.j(text)
end

private def model(id : String) : CrystalLLM::Model
  BedrockSpec.register
  CrystalLLM.models.find(id, provider: :bedrock)
end

private def history(id : String, replayed : String) : Array(CrystalLLM::Message)
  thought = CrystalLLM::Message.new(role: "assistant", content: "Done", model: id, raw_reasoning: j(replayed),
    thinking: CrystalLLM::Thinking.build(text: "Hm", signature: "signed"))
  [BedrockSpec.user("First"), thought, BedrockSpec.user("Second")]
end

private def render(id : String, messages : Array(CrystalLLM::Message), protocol : String? = nil,
                   provider_options = CrystalLLM::Protocol::Payload.new) : CrystalLLM::Protocol::Payload
  BedrockSpec.provider.render(messages, tools: BedrockSpec.tools, temperature: nil, model: model(id), protocol: protocol,
    provider_options: provider_options)
end

private ANTHROPIC_BLOCKS = %({"anthropic": [{"type": "thinking", "thinking": "Hm", "signature": "signed"}]})
private CONVERSE_BLOCKS  = %({"converse": [{"reasoningContent": {"reasoningText": {"text": "Hm", "signature": "signed"}}}]})
private DROP             = %({"prefix_mismatch_behavior": "drop_block"})

describe "Bedrock thinking" do
  describe "block binding on Bedrock InvokeModel" do
    it "sends the binding and its beta in the body, from the first request on" do
      reply = %({"content": [{"type": "text", "text": "Hi"}], "usage": {}})
      BedrockSpec.with_server(BedrockSpec.json_handler(reply)) do |base, requests|
        provider = BedrockSpec.provider(BedrockSpec.config(base))
        provider.complete(history("eu.anthropic.claude-opus-5-5", ANTHROPIC_BLOCKS), tools: BedrockSpec.tools,
          temperature: nil, model: model("eu.anthropic.claude-opus-5-5"))
        provider.complete([BedrockSpec.user("Hello")], tools: BedrockSpec.tools, temperature: nil,
          model: model("eu.anthropic.claude-haiku-5-5"))

        requests.map(&.resource).should eq(["/model/eu.anthropic.claude-opus-5-5/invoke",
                                            "/model/eu.anthropic.claude-haiku-5-5/invoke"])
        requests.each do |request|
          body = JSON.parse(request.body)
          body["thinking"].should eq(j(%({"type": "adaptive", "block_binding": #{DROP}})))
          body["anthropic_beta"].should eq(j([BETA].to_json))
        end
      end
    end
  end

  describe "block binding on Bedrock Converse" do
    it "sends the binding and its beta in the additional fields, before any thinking is in the history" do
      render("eu.anthropic.claude-opus-5-5", history("eu.anthropic.claude-opus-5-5", CONVERSE_BLOCKS), "converse")["additionalModelRequestFields"]
        .should eq(j(%({"thinking": {"type": "adaptive", "block_binding": #{DROP}}, "anthropic_beta": ["#{BETA}"]})))
      render("eu.anthropic.claude-sonnet-5-5", [BedrockSpec.user("First")], "converse")["additionalModelRequestFields"]
        .should eq(j(%({"thinking": {"type": "adaptive", "block_binding": #{DROP}}, "anthropic_beta": ["#{BETA}"]})))
    end

    it "keeps its beta beside betas from provider options" do
      options = j(%({"additionalModelRequestFields": {"anthropic_beta": ["other-beta"]}})).as_h
      render("eu.anthropic.claude-opus-5-5", history("eu.anthropic.claude-opus-5-5", CONVERSE_BLOCKS), "converse",
        options).dig("additionalModelRequestFields", "anthropic_beta").should eq(j(%(["other-beta", "#{BETA}"])))
    end

    it "keeps thinking off when the chat turned it off" do
      off = j(%({"reasoning_config": {"type": "disabled"}})).as_h
      BedrockSpec.converse(model("eu.anthropic.claude-opus-5-5")).bind_thinking(off, model("eu.anthropic.claude-opus-5-5"))
        .should eq(off)
    end

    it "leaves models that do not bind alone" do
      render("eu.anthropic.claude-haiku-4-5-20251001-v1:0", history("eu.anthropic.claude-haiku-4-5-20251001-v1:0",
        CONVERSE_BLOCKS), "converse").has_key?("additionalModelRequestFields").should be_false
    end
  end

  describe "thinking controls" do
    it "uses the between_tools off control for regional Sonnet 5.5 ids and the Mantle id" do
      BedrockSpec.register
      %w[us.anthropic.claude-sonnet-5-5 global.anthropic.claude-sonnet-5-5 eu.anthropic.claude-sonnet-5-5
        anthropic.claude-sonnet-5-5].each do |id|
        entry = BedrockSpec.model(id, reasoning_options: [j(%({"type": "effort", "values": ["low", "medium", "high", "xhigh", "max"]})).as_h])

        CrystalLLM::Thinking::Controls.new(entry).disable.should eq({"enabled" => JSON::Any.new(false)})
        CrystalLLM::Thinking::Config.disabled.resolve(entry).not_nil!.enabled.should be_false
      end
    end

    it "uses between-tools thinking for regional Bedrock Sonnet 5.5" do
      sonnet = model("us.anthropic.claude-sonnet-5-5")
      off = CrystalLLM::Thinking::Config.disabled.resolve(sonnet)
      reply = %({"content": [{"type": "text", "text": "Hello"}], "usage": {"input_tokens": 5, "output_tokens": 1}})
      BedrockSpec.with_server(BedrockSpec.json_handler(reply)) do |base, requests|
        response = BedrockSpec.provider(BedrockSpec.config(base)).complete([BedrockSpec.user("Reply with the single word Hello.")],
          tools: BedrockSpec.tools, temperature: nil, model: sonnet, thinking: off, max_output_tokens: 128)

        JSON.parse(requests.first.body)["thinking"].should eq(j(%({"type": "between_tools"})))
        response.content.to_s.should contain("Hello")
        response.tokens.output.not_nil!.should be > 0
      end
    end
  end
end
