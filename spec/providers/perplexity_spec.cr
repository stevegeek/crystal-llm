# ported from spec/ruby_llm/providers/perplexity_spec.rb @ ruby_llm 2.3.0
#
# ruby_llm's examples here all need the Perplexity API itself (`:live`):
# answering, streaming, and continuing through a preset, a local tool call,
# and JSON Schema output. Their offline counterparts are in
# spec/protocols/perplexity/agent_spec.cr. These examples cover the
# provider's registration and wiring.
require "./perplexity_helper"

describe CrystalLLM::Providers::Perplexity do
  it "registers its protocols, Chat Completions first" do
    CrystalLLM::Provider.register(:perplexity, CrystalLLM::Providers::Perplexity)

    CrystalLLM::Provider.resolve(:perplexity).should eq(CrystalLLM::Providers::Perplexity)
    CrystalLLM::Providers::Perplexity.slug.should eq("perplexity")
    CrystalLLM::Providers::Perplexity.default_protocol.should eq("chat_completions")
    CrystalLLM::Providers::Perplexity.protocols.keys.should eq(%w[chat_completions router_chat_completions files
      agent_responses decisions research web])
    CrystalLLM::Providers::Perplexity.protocols["router_chat_completions"]
      .should eq(CrystalLLM::Protocols::Perplexity::Router)
  end

  it "declares its configuration" do
    CrystalLLM::Providers::Perplexity.configuration_options.should eq(%w[perplexity_api_key perplexity_api_base])
    CrystalLLM::Providers::Perplexity.configuration_requirements.should eq(%w[perplexity_api_key])
    CrystalLLM::Providers::Perplexity.configured?(CrystalLLM::Configuration.new).should be_false
    CrystalLLM::Providers::Perplexity.configured?(PerplexitySpec.config).should be_true
    CrystalLLM::Providers::Perplexity.models_dev_provider_ids.should eq(%w[perplexity perplexity-agent])
    CrystalLLM::Providers::Perplexity.local?.should be_false
  end

  it "defaults to Perplexity's API and sends a bearer token as JSON" do
    provider = PerplexitySpec.provider

    provider.api_base.should eq("https://api.perplexity.ai")
    provider.headers.should eq({"Authorization" => "Bearer test", "Content-Type" => "application/json",
                                "X-Pplx-Integration" => "crystal-llm"})
    PerplexitySpec.provider("https://gateway.test/perplexity").api_base.should eq("https://gateway.test/perplexity")
  end

  it "rejects a base that names an endpoint" do
    %w[https://api.perplexity.ai/chat/completions https://api.perplexity.ai/v1/agent
      https://api.perplexity.ai/v1/embeddings https://api.perplexity.ai/v1/decisions].each do |base|
      expect_raises(CrystalLLM::ConfigurationError, /perplexity_api_base should look like .*without/) do
        PerplexitySpec.provider(base)
      end
    end
  end

  it "runs chat on the Agent API and every other operation on Chat Completions" do
    provider = PerplexitySpec.provider
    model = PerplexitySpec.model

    provider.protocol_for(model, CrystalLLM::Provider::Request.new)
      .should eq(CrystalLLM::Providers::Perplexity.protocols["agent_responses"])
    provider.protocol_for(model, CrystalLLM::Provider::Request.new(operation: "embed"))
      .should eq(CrystalLLM::Providers::Perplexity::ChatCompletions)
    CrystalLLM::Providers::Perplexity.new(PerplexitySpec.config.tap(&.perplexity_protocol=("router_chat_completions")))
      .render([PerplexitySpec.user("Hi")], tools: CompatSpec.tools, temperature: nil, model: model)
      .has_key?("messages").should be_true
  end

  it "completes through the Agent API by default" do
    reply = FakeLLM.json({id: "resp_1", status: "completed", model: PerplexitySpec::AGENT_MODEL,
                          output: [{type: "message", role: "assistant", content: [{type: "output_text", text: "Hi"}]}],
                          usage: {input_tokens: 2, output_tokens: 1}})
    CompatSpec.with_server(reply) do |base, requests|
      message = PerplexitySpec.provider(base).complete([PerplexitySpec.user("Hello")], tools: CompatSpec.tools,
        temperature: nil, model: PerplexitySpec.model)

      requests.first.resource.should eq("/v1/agent")
      message.content.should eq("Hi")
    end
  end
end
