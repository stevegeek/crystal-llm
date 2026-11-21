# ported from spec/ruby_llm/providers/azure/chat_completions_spec.rb @ ruby_llm 2.2.3
require "../../spec_helper"
require "../../support/azure_provider"

private def protocol_for(api_base : String, *, api_key : String? = "azure-key", auth_token : String? = nil,
                         model : CrystalLLM::Model? = nil) : AzureSpec::ChatCompletions
  AzureSpec.chat_completions(api_base, model, api_key: api_key, auth_token: auth_token)
end

private def provider_for(api_base : String, **options) : CrystalLLM::Providers::Azure
  AzureSpec.provider(api_base, **options)
end

private def grok_usage : Hash(String, JSON::Any)
  AzureSpec.json({prompt_tokens: 212, completion_tokens: 18, total_tokens: 230,
                  prompt_tokens_details: {text_tokens: 212, cached_tokens: 159}}).as_h
end

private def openai_usage : Hash(String, JSON::Any)
  AzureSpec.json({prompt_tokens: 2_048, completion_tokens: 18, total_tokens: 2_066,
                  prompt_tokens_details: {cached_tokens: 1_024}}).as_h
end

private def completion_tokens(model : CrystalLLM::Model?, usage : Hash(String, JSON::Any)) : CrystalLLM::Tokens
  body = AzureSpec.json({choices: [{message: {role: "assistant", content: "Done"}}], usage: usage})

  protocol_for("https://res.services.ai.azure.com", model: model).probe_parse_completion_body(body, raw: nil)
    .not_nil!.tokens
end

describe CrystalLLM::Providers::Azure::ChatCompletions do
  describe "#azure_endpoint" do
    it "posts straight to a base that already names the chat endpoint" do
      protocol = protocol_for(
        "https://res.openai.azure.com/openai/deployments/gpt/chat/completions?api-version=2025-01-01")

      protocol.azure_endpoint(:chat).should eq("")
    end

    it "appends the chat path to a deployment base" do
      protocol = protocol_for("https://res.openai.azure.com/openai/deployments/gpt")

      protocol.azure_endpoint(:chat).should eq("chat/completions?api-version=2024-05-01-preview")
    end

    it "keeps the api-version the deployment base already carries" do
      protocol = protocol_for("https://res.openai.azure.com/openai/deployments/gpt?api-version=2025-01-01")

      protocol.azure_endpoint(:chat).should eq("chat/completions?api-version=2025-01-01")
    end

    it "omits the api-version on an openai/v1 base that does not pin one" do
      protocol = protocol_for("https://res.openai.azure.com/openai/v1")

      protocol.azure_endpoint(:chat).should eq("chat/completions")
    end

    it "routes a resource base through the models path" do
      protocol = protocol_for("https://res.services.ai.azure.com")

      protocol.azure_endpoint(:chat).should eq("models/chat/completions?api-version=2024-05-01-preview")
    end

    it "routes a base ending in /models through the resource, not /models/models" do
      provider = provider_for("https://res.services.ai.azure.com/models")
      protocol = CrystalLLM::Providers::Azure::ChatCompletions.new(provider, nil)

      provider.connection.connection.build_url(protocol.azure_endpoint(:chat)).to_s.should eq(
        "https://res.services.ai.azure.com/models/chat/completions?api-version=2024-05-01-preview")
    end

    it "posts chat and responses under the openai/v1 base a /responses URL names" do
      provider = provider_for("https://res.openai.azure.com/openai/v1/responses")
      responses = CrystalLLM::Providers::Azure::Responses.new(provider, nil)
      chat = CrystalLLM::Providers::Azure::ChatCompletions.new(provider, nil)

      provider.connection.connection.build_url(chat.completion_url).to_s
        .should eq("https://res.openai.azure.com/openai/v1/chat/completions")
      responses.completion_url.should eq("https://res.openai.azure.com/openai/v1/responses")
    end

    it "resolves embeddings relative to a deployment or openai/v1 base" do
      protocol_for("https://res.openai.azure.com/openai/v1").azure_endpoint(:embeddings).should eq("embeddings")
      protocol_for("https://res.openai.azure.com/openai/deployments/ada?api-version=2025-01-01")
        .azure_endpoint(:embeddings).should eq("embeddings?api-version=2025-01-01")
    end

    it "defaults the api-version on a deployment base that does not pin one" do
      protocol = protocol_for("https://res.openai.azure.com/openai/deployments/ada")

      protocol.azure_endpoint(:embeddings).should eq("embeddings?api-version=2024-05-01-preview")
    end

    it "resolves embeddings against the host root for a resource base" do
      protocol = protocol_for("https://res.services.ai.azure.com")

      protocol.azure_endpoint(:embeddings).should eq("https://res.services.ai.azure.com/openai/v1/embeddings")
    end

    it "resolves models relative to an openai/v1 base" do
      protocol = protocol_for("https://res.openai.azure.com/openai/v1")

      protocol.azure_endpoint(:models).should eq("models?api-version=preview")
    end

    it "resolves models against the host root otherwise" do
      protocol = protocol_for("https://res.openai.azure.com/openai/deployments/gpt")

      protocol.azure_endpoint(:models).should eq("https://res.openai.azure.com/openai/v1/models?api-version=preview")
    end

    it "rejects an unknown endpoint kind" do
      protocol = protocol_for("https://res.openai.azure.com/openai/v1")

      expect_raises(ArgumentError, /Unknown Azure endpoint kind/) { protocol.azure_endpoint(:images) }
    end

    it "names the endpoints of the operations it serves" do
      protocol = protocol_for("https://res.openai.azure.com/openai/v1")

      protocol.completion_url.should eq("chat/completions")
      protocol.embedding_url(model: "text-embedding-3-small").should eq("embeddings")
      protocol.models_url.should eq("models?api-version=preview")
    end
  end

  describe "provider base parsing" do
    it "exposes an openai/v1 base as-is" do
      provider_for("https://res.openai.azure.com/openai/v1").azure_openai_v1_base
        .should eq("https://res.openai.azure.com/openai/v1")
    end

    it "derives the openai/v1 base from a deployment base" do
      provider_for("https://res.openai.azure.com/openai/deployments/gpt").azure_openai_v1_base
        .should eq("https://res.openai.azure.com/openai/v1")
    end

    it "strips trailing slashes before parsing" do
      provider_for("https://res.services.ai.azure.com/").azure_base_parts.should eq(
        CrystalLLM::Providers::Azure::BaseParts.new(path_base: "https://res.services.ai.azure.com",
          root: "https://res.services.ai.azure.com", mode: "resource_base", version: nil))
    end
  end

  describe "authentication" do
    it "sends the api key when one is configured" do
      provider_for("https://res.openai.azure.com/openai/v1").headers.should eq({"api-key" => "azure-key"})
    end

    it "falls back to a bearer token" do
      provider_for("https://res.openai.azure.com/openai/v1", api_key: nil, auth_token: "entra-token").headers
        .should eq({"Authorization" => "Bearer entra-token"})
    end

    it "reports both missing settings" do
      expect_raises(CrystalLLM::ConfigurationError, /azure_api_base, azure_api_key or azure_ai_auth_token/) do
        CrystalLLM::Providers::Azure.new(CrystalLLM::Configuration.new)
      end
    end

    it "reports only the missing credential" do
      config = CrystalLLM::Configuration.new
      config.azure_api_base = "https://res.openai.azure.com/openai/v1"

      expect_raises(CrystalLLM::ConfigurationError,
        /Missing configuration for Azure: azure_api_key or azure_ai_auth_token/) do
        CrystalLLM::Providers::Azure.new(config)
      end
    end
  end

  describe "usage" do
    it "reports every prompt token of a Grok reply as input beside its cache reads" do
      grok = CrystalLLM.models.find("grok-4-1-fast-non-reasoning", provider: :azure)

      tokens = completion_tokens(grok, grok_usage)

      {tokens.input, tokens.output, tokens.cache_read}.should eq({212, 18, 159})
    end

    it "reports every prompt token of a streamed Grok reply as input" do
      grok = CrystalLLM.models.find("grok-4-1-fast-non-reasoning", provider: :azure)
      chunk = protocol_for("https://res.services.ai.azure.com", model: grok)
        .probe_build_chunk(AzureSpec.json({choices: [{delta: {} of String => String}], usage: grok_usage}).as_h)

      {chunk.tokens.input, chunk.tokens.cache_read}.should eq({212, 159})
    end

    it "keeps the prompt tokens when the cache reads exceed them" do
      grok = CrystalLLM.models.find("grok-4-1-fast-non-reasoning", provider: :azure)
      usage = AzureSpec.json({prompt_tokens: 7, completion_tokens: 1, total_tokens: 8,
                              prompt_tokens_details: {text_tokens: 7, cached_tokens: 162}}).as_h

      tokens = completion_tokens(grok, usage)

      {tokens.input, tokens.cache_read}.should eq({7, 162})
    end

    it "reads a deployment of a Grok model the same way" do
      CrystalLLM::Provider.register(:azure, CrystalLLM::Providers::Azure)
      config = CrystalLLM::Configuration.new
      config.azure_deployments = {"prod-chat" => "grok-4-1-fast-non-reasoning"}
      deployment = CrystalLLM.models.find("prod-chat", provider: :azure, config: config)

      tokens = completion_tokens(deployment, grok_usage)

      {tokens.input, tokens.cache_read}.should eq({212, 159})
    end

    it "reads a Grok model the registry lists without a family the same way" do
      grok = AzureSpec.model("grok-4.3")

      tokens = completion_tokens(grok, grok_usage)

      {tokens.input, tokens.cache_read}.should eq({212, 159})
    end

    it "subtracts cache reads from the prompt tokens of other models" do
      gpt = CrystalLLM.models.find("gpt-5.6-luna", provider: :azure)

      tokens = completion_tokens(gpt, openai_usage)

      {tokens.input, tokens.cache_read}.should eq({1_024, 1_024})
    end

    it "subtracts cache reads when no model is known, as in batch results" do
      tokens = completion_tokens(nil, openai_usage)

      {tokens.input, tokens.cache_read}.should eq({1_024, 1_024})
    end
  end
end
