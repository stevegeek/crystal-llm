# Crystal-only: DeepSeek provider registration and wiring.

# The registration and wiring of the DeepSeek provider. ruby_llm covers
# these through its shared provider examples and recorded conversations; the
# dialect itself is in spec/providers/deepseek/.
require "../spec_helper"
require "../support/compatible_providers"

private def config(base : String? = nil) : CrystalLLM::Configuration
  CompatSpec.config do |config|
    config.deepseek_api_key = "test-key"
    config.deepseek_api_base = base
  end
end

private def provider(base : String? = nil) : CrystalLLM::Providers::DeepSeek
  CrystalLLM::Providers::DeepSeek.new(config(base))
end

private def model : CrystalLLM::Model
  CompatSpec.model("deepseek-v4-flash", "deepseek")
end

describe CrystalLLM::Providers::DeepSeek do
  it "registers its protocols, Chat Completions first" do
    CrystalLLM::Provider.register(:deepseek, CrystalLLM::Providers::DeepSeek)

    CrystalLLM::Provider.resolve(:deepseek).should eq(CrystalLLM::Providers::DeepSeek)
    CrystalLLM::Providers::DeepSeek.slug.should eq("deepseek")
    CrystalLLM::Providers::DeepSeek.protocols.should eq({
      "chat_completions" => CrystalLLM::Providers::DeepSeek::ChatCompletions,
      "responses"        => CrystalLLM::Providers::DeepSeek::Responses,
      "files"            => CrystalLLM::Protocols::DeepSeek::Files,
      "web"              => CrystalLLM::Protocols::DeepSeek::Web,
    })
    CrystalLLM::Providers::DeepSeek.default_protocol.should eq("chat_completions")
    provider.files?.should be_true
  end

  it "declares its configuration" do
    CrystalLLM::Providers::DeepSeek.configuration_options.should eq(%w[deepseek_api_key deepseek_api_base])
    CrystalLLM::Providers::DeepSeek.configuration_requirements.should eq(%w[deepseek_api_key])
    CrystalLLM::Providers::DeepSeek.configured?(CrystalLLM::Configuration.new).should be_false
    CrystalLLM::Providers::DeepSeek.configured?(config).should be_true
    CrystalLLM::Providers::DeepSeek.models_dev_provider_ids.should eq(%w[deepseek])
    CrystalLLM::Providers::DeepSeek.local?.should be_false
  end

  it "defaults to DeepSeek's API, without /v1, and sends a bearer token" do
    provider.api_base.should eq("https://api.deepseek.com")
    provider.headers.should eq({"Authorization" => "Bearer test-key"})
    provider("https://proxy.example.com/deepseek").api_base.should eq("https://proxy.example.com/deepseek")
    expect_raises(CrystalLLM::ConfigurationError, /deepseek_api_base should look like/) do
      provider("https://api.deepseek.com/chat/completions")
    end
  end

  it "identifies the account by its address and key" do
    identity = provider.account_identity

    identity.should eq(provider.account_identity)
    identity.should_not eq(provider("https://proxy.example.com").account_identity)
    identity.to_s.should_not contain("test-key")
  end

  describe "capabilities" do
    it "adds tool_choice to models that call functions" do
      CrystalLLM::Providers::DeepSeek.capabilities.should eq(CrystalLLM::Providers::DeepSeek::Capabilities)
      modalities = {} of String => JSON::Any

      CrystalLLM::Providers::DeepSeek::Capabilities
        .augment(%w[streaming function_calling], model_id: "deepseek-v4-flash", modalities: modalities)
        .should eq(%w[streaming function_calling tool_choice])
      CrystalLLM::Providers::DeepSeek::Capabilities
        .augment(%w[streaming], model_id: "deepseek-v4-flash", modalities: modalities)
        .should eq(%w[streaming])
    end
  end

  describe "chat" do
    it "posts to chat/completions and counts cache hits and misses" do
      reply = FakeLLM.json({model:   "deepseek-v4-flash",
                            choices: [{message: {role: "assistant", content: "Hi", reasoning_content: "Greet."},
                                       finish_reason: "stop"}],
                            usage: {prompt_tokens: 30, completion_tokens: 5, prompt_cache_hit_tokens: 20,
                                    prompt_cache_miss_tokens: 10}})
      CompatSpec.with_server(reply) do |base, requests|
        messages = [CrystalLLM::Message.new(role: "system", content: "Be brief"), CompatSpec.user("Hello")]
        message = provider(base).complete(messages, tools: CompatSpec.tools, temperature: 0.2, model: model,
          max_output_tokens: 32_i64, end_user: "user-7")

        message.content.should eq("Hi")
        message.thinking.try(&.text).should eq("Greet.")
        message.tokens.input.should eq(10)
        message.tokens.cache_read.should eq(20)
        message.tokens.output.should eq(5)
        requests.first.resource.should eq("/chat/completions")
        body = CompatSpec.body(requests.first)
        body["messages"].as_a.map(&.["role"].as_s).should eq(%w[system user])
        body["temperature"].should eq(0.2)
        body["max_tokens"].should eq(32)
        body["user_id"].should eq("user-7")
        body.as_h.has_key?("safety_identifier").should be_false
      end
    end

    it "streams reasoning and content" do
      streamed = FakeLLM.stream(
        %({"model": "deepseek-v4-flash", "choices": [{"delta": {"reasoning_content": "Greet."}}]}),
        %({"model": "deepseek-v4-flash", "choices": [{"delta": {"content": "Hi"}, "finish_reason": "stop"}]}),
        %({"model": "deepseek-v4-flash", "choices": [], "usage": {"prompt_tokens": 4, "completion_tokens": 2}}))
      CompatSpec.with_server(streamed) do |base, requests|
        chunks = [] of CrystalLLM::Chunk
        message = provider(base).complete([CompatSpec.user("Hello")], tools: CompatSpec.tools, temperature: nil,
          model: model) { |chunk| chunks << chunk }

        message.content.should eq("Hi")
        message.thinking.try(&.text).should eq("Greet.")
        chunks.compact_map(&.thinking).map(&.text).should eq(["Greet."])
        CompatSpec.body(requests.first)["stream"].should eq(true)
      end
    end

    it "lists models from the OpenAI-shaped catalog" do
      CompatSpec.with_server(FakeLLM.json({object: "list", data: [{id: "deepseek-v4-flash", object: "model",
                                                                   owned_by: "deepseek"}]})) do |base, requests|
        CrystalLLM::Provider.register(:deepseek, CrystalLLM::Providers::DeepSeek)
        models = provider(base).list_models

        requests.first.resource.should eq("/models")
        models.map(&.id).should eq(["deepseek-v4-flash"])
        models.first.provider.should eq("deepseek")
      end
    end
  end
end
