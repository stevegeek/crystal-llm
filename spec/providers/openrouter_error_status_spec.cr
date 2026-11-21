# ported from spec/ruby_llm/providers/openrouter_error_status_spec.rb @ ruby_llm 2.2.3.

require "../spec_helper"
require "../support/openrouter_provider"

private FAILURE = %({"error": {"code": 502, "message": "Provider returned error"}})
private ANSWER  = %({"model": "openai/gpt-5.6-luna", "usage": {"prompt_tokens": 1, "completion_tokens": 1},
  "choices": [{"finish_reason": "stop", "message": {"role": "assistant", "content": "The \\"error\\" was fixed"}}]})

private def ask(provider : CrystalLLM::Providers::OpenRouter) : CrystalLLM::Message
  provider.complete([OpenAISpec.user("Hello")], tools: OpenAISpec.tools, temperature: nil,
    model: OpenRouterSpec.model("openai/gpt-5.6-luna"))
end

describe CrystalLLM::Providers::OpenRouter do
  describe "#error_status" do
    it "retries an error sent with HTTP 200" do
      OpenRouterSpec.with_server(FakeLLM.json(FAILURE), FakeLLM.json(ANSWER)) do |provider, requests|
        ask(provider).content.should eq(%(The "error" was fixed))
        requests.size.should eq(2)
      end
    end

    it "retries an empty body" do
      OpenRouterSpec.with_server(FakeLLM.json(""), FakeLLM.json(ANSWER)) do |provider, requests|
        ask(provider).content.should eq(%(The "error" was fixed))
        requests.size.should eq(2)
      end
    end

    it "raises the class of the code the body names" do
      reply = FakeLLM.json(%({"error": {"code": 429, "message": "Slow down"}}))

      OpenRouterSpec.with_server(reply) do |provider, _requests|
        expect_raises(CrystalLLM::RateLimitError, "Slow down") { ask(provider) }
      end
    end

    it "keeps a code of exactly 400 and ignores an error that is not an object" do
      OpenRouterSpec.with_server(FakeLLM.json(%({"error": {"code": 400, "message": "Bad"}}))) do |provider, _requests|
        expect_raises(CrystalLLM::BadRequestError, "Bad") { ask(provider) }
      end

      not_an_object = CrystalLLM::Transport::Response.new(status: 200, body: JSON.parse(%({"error": "none"})))
      OpenRouterSpec.provider.error_status(not_an_object).should be_nil
    end

    it "treats an error without a numeric code as a failed upstream" do
      reply = FakeLLM.json(%({"error": {"code": "upstream", "message": "No luck"}}))

      OpenRouterSpec.with_server(reply) do |provider, requests|
        expect_raises(CrystalLLM::ServiceUnavailableError, "No luck") { ask(provider) }
        requests.size.should eq(2)
      end
    end

    it "treats a code below 400 as a failed upstream" do
      response = CrystalLLM::Transport::Response.new(status: 200,
        body: JSON.parse(%({"error": {"code": 200, "message": "odd"}})))

      OpenRouterSpec.provider.error_status(response).should eq(502)
    end

    it "raises a CrystalLLM error for a failed embedding" do
      OpenRouterSpec.with_server(FakeLLM.json(FAILURE)) do |provider, _requests|
        expect_raises(CrystalLLM::ServiceUnavailableError) do
          provider.embed("Hello", model: OpenRouterSpec.model("qwen/qwen3-embedding-8b"), dimensions: nil)
        end
      end
    end

    it "leaves a stream alone, whose body is empty here" do
      reply = FakeLLM.stream(%({"choices": [{"delta": {"content": "Hi"}, "finish_reason": "stop"}]}))

      OpenRouterSpec.with_server(reply) do |provider, _requests|
        message = provider.complete([OpenAISpec.user("Hello")], tools: OpenAISpec.tools, temperature: nil,
          model: OpenRouterSpec.model("openai/gpt-5.6-luna")) { }

        message.content.should eq("Hi")
      end
    end
  end

  describe "configuration" do
    it "names the app requests are attributed to" do
      config = OpenRouterSpec.config
      config.openrouter_app_url = "https://example.com/app"
      config.openrouter_app_name = "Example"

      OpenRouterSpec.provider(config).headers.should eq({
        "Authorization"      => "Bearer test-key",
        "HTTP-Referer"       => "https://example.com/app",
        "X-OpenRouter-Title" => "Example",
      })
      OpenRouterSpec.provider.headers["HTTP-Referer"].should eq(CrystalLLM::Providers::OpenRouter::DEFAULT_APP_URL)
    end

    it "registers as openrouter with its four protocols" do
      CrystalLLM::Provider.register(:openrouter, CrystalLLM::Providers::OpenRouter)

      CrystalLLM::Provider.resolve(:openrouter).should eq(CrystalLLM::Providers::OpenRouter)
      CrystalLLM::Providers::OpenRouter.protocols.keys.should eq(%w[chat_completions responses files system_one])
      CrystalLLM::Providers::OpenRouter.configured?(OpenRouterSpec.config).should be_true
      CrystalLLM::Providers::OpenRouter.configured?(CrystalLLM::Configuration.new).should be_false
    end

    it "knows its endpoints, identity, and registry ids" do
      provider = OpenRouterSpec.provider

      provider.api_base.should eq("https://openrouter.ai/api/v1")
      provider.batch_api_base.should eq("https://openrouter.ai/api/v1/batches")
      provider.account_identity.should eq(OpenRouterSpec.provider.account_identity)
      CrystalLLM::Providers::OpenRouter.models_dev_provider_ids.should eq(["openrouter"])
      CrystalLLM::Providers::OpenRouter.configuration_requirements.should eq(["openrouter_api_key"])
      expect_raises(CrystalLLM::ConfigurationError) do
        OpenRouterSpec.provider(OpenRouterSpec.config("https://openrouter.ai/api/v1/chat/completions"))
      end
    end
  end
end
