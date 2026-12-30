# ported from spec/ruby_llm/providers/azure_spec.rb @ ruby_llm 2.2.3
#
# Also holds the Azure examples of provider_spec.rb,
# protocols/chat_completions/{chat,media}_spec.rb,
# protocols/responses/media_spec.rb, protocols/responses/streaming_spec.rb and
# providers/openai/responses_spec.rb.
require "../spec_helper"
require "../support/azure_provider"

private def gpt4o : CrystalLLM::Model
  model_from(%({"id": "gpt-4o", "name": "gpt-4o", "provider": "azure", "context_window": 128000,
    "capabilities": ["function_calling"],
    "pricing": {"text_tokens": {"standard": {"input_per_million": 2.5, "output_per_million": 10.0}}}}))
end

private def deployments_config(deployments : Hash(String, String)) : CrystalLLM::Configuration
  config = AzureSpec.config("https://acme.openai.azure.com", api_key: "test-key")
  config.azure_deployments = deployments
  config
end

private def request(operation : String? = nil) : CrystalLLM::Provider::Request
  CrystalLLM::Provider::Request.new(operation: operation)
end

describe CrystalLLM::Providers::Azure do
  before_each { CrystalLLM::Provider.register(:azure, CrystalLLM::Providers::Azure) }

  describe "azure_deployments" do
    it "finds a declared deployment under its own name with the model it deploys" do
      config = deployments_config({"gpt-4o-global" => "gpt-4o"})
      registry = CrystalLLM::Models.new([gpt4o])

      model = registry.find("gpt-4o-global", provider: :azure, config: config)

      model.id.should eq("gpt-4o-global")
      model.to_h.reject("id", "metadata").should eq(gpt4o.to_h.reject("id", "metadata"))
      model.metadata.should eq(gpt4o.metadata.merge({"deployed_model_id" => JSON::Any.new("gpt-4o")}))
    end

    it "resolves an alias the deployment points to" do
      config = deployments_config({"my-haiku" => "claude-haiku-4-5"})
      haiku = model_from(%({"id": "claude-haiku-4-5-20251001", "provider": "azure", "context_window": 200000}))

      model = CrystalLLM::Models.new([haiku]).find("my-haiku", provider: :azure, config: config)

      {model.id, model.context_window}.should eq({"my-haiku", 200_000})
    end

    it "prefers a declared deployment over an alias with the same name" do
      config = deployments_config({"claude-opus-4-5" => "gpt-4o"})
      opus = model_from(%({"id": "claude-opus-4-5-20251101", "provider": "azure", "context_window": 200000}))

      model = CrystalLLM::Models.new([gpt4o, opus]).find("claude-opus-4-5", provider: :azure, config: config)

      {model.id, model.context_window}.should eq({"claude-opus-4-5", 128_000})
    end

    it "leaves undeclared names as they are" do
      config = deployments_config({"gpt-4o-global" => "gpt-4o"})
      original = gpt4o
      registry = CrystalLLM::Models.new([original])

      registry.find("gpt-4o", provider: :azure, config: config).should be(original)
      expect_raises(CrystalLLM::ModelNotFoundError) do
        registry.find("my-deployment", provider: :azure, config: config)
      end
    end

    it "raises instead of assuming a model when a deployment points to an unknown one" do
      config = deployments_config({"gpt-4o-global" => "gtp-4o"})

      expect_raises(CrystalLLM::ConfigurationError, /"gpt-4o-global" points to unknown model "gtp-4o"/) do
        CrystalLLM::Models.resolve("gpt-4o-global", provider: :azure, config: config)
      end
    end

    # ruby_llm builds a chat; the chat's model is the one Models.resolve
    # returns.
    it "gives a chat the deployment name and the registry entry instead of an assumed model" do
      config = deployments_config({"gpt-4o-global" => "gpt-4o"})

      model, provider = CrystalLLM::Models.resolve("gpt-4o-global", provider: :azure, config: config)

      model.not_nil!.id.should eq("gpt-4o-global")
      deployed = CrystalLLM.models.find("gpt-4o", provider: :azure).metadata
        .merge({"deployed_model_id" => JSON::Any.new("gpt-4o")})
      model.not_nil!.metadata.should eq(deployed)
      provider.should be_a(CrystalLLM::Providers::Azure)
    end

    it "reads the deployment for a model id" do
      config = deployments_config({"prod-chat" => "grok-4-1-fast-non-reasoning"})

      CrystalLLM::Providers::Azure.deployed_model_id("prod-chat", config).should eq("grok-4-1-fast-non-reasoning")
      CrystalLLM::Providers::Azure.deployed_model_id("other", config).should be_nil
      CrystalLLM::Providers::Azure.deployed_model_id("prod-chat", AzureSpec.config).should be_nil
    end
  end

  describe "registration" do
    it "registers its protocols, chat completions first" do
      CrystalLLM::Providers::Azure.protocols.keys
        .should eq(%w[chat_completions responses files vector_stores cohere mistral decisions speech])
      CrystalLLM::Providers::Azure.default_protocol.should eq("chat_completions")
      CrystalLLM::Providers::Azure.protocols["files"].should eq(CrystalLLM::Protocols::Azure::Files)
      CrystalLLM::Providers::Azure.protocols["speech"].should eq(CrystalLLM::Protocols::Azure::Speech)
      CrystalLLM::Providers::Azure.protocols["chat_completions"].batches?.should be_true
    end

    it "declares its configuration" do
      CrystalLLM::Providers::Azure.configuration_options
        .should eq(%w[azure_api_base azure_api_key azure_ai_auth_token azure_deployments])
      CrystalLLM::Providers::Azure.configuration_requirements.should eq(%w[azure_api_base])
      CrystalLLM::Providers::Azure.configured?(CrystalLLM::Configuration.new).should be_false
      CrystalLLM::Providers::Azure.configured?(AzureSpec.config).should be_true
      CrystalLLM::Providers::Azure.configured?(AzureSpec.config(api_key: nil, auth_token: "token")).should be_true
      CrystalLLM::Providers::Azure.configured?(AzureSpec.config(api_key: nil)).should be_false
      CrystalLLM::Providers::Azure.assume_models_exist?.should be_true
      CrystalLLM::Providers::Azure.models_dev_provider_ids.should eq(%w[azure])
      CrystalLLM::Providers::Azure.open_telemetry_name.should eq("azure.ai.openai")
    end

    it "sends images at their original detail and bills batches at half price" do
      provider = AzureSpec.provider

      provider.original_image_detail?.should be_true
      provider.batch_cost_multiplier(model: AzureSpec.model("gpt-4o"), component: CrystalLLM::Cost::Component::Input)
        .should eq(0.5)
    end
  end

  describe "#api_base" do
    it "keeps a resource base" do
      AzureSpec.provider("https://res.openai.azure.com").api_base.should eq("https://res.openai.azure.com")
    end

    it "reads a base ending in /models as the resource" do
      AzureSpec.provider("https://res.services.ai.azure.com/models").api_base
        .should eq("https://res.services.ai.azure.com")
      AzureSpec.provider("https://res.services.ai.azure.com/models/?api-version=2024-05-01-preview").api_base
        .should eq("https://res.services.ai.azure.com?api-version=2024-05-01-preview")
    end

    it "reads a base ending in /openai/v1/responses as the openai/v1 base" do
      AzureSpec.provider("https://res.openai.azure.com/openai/v1/responses").api_base
        .should eq("https://res.openai.azure.com/openai/v1")
    end
  end

  describe "#account_identity" do
    it "is the openai/v1 base of the resource, whichever credential signs" do
      key = AzureSpec.provider("https://res.openai.azure.com/openai/deployments/gpt")
      token = AzureSpec.provider("https://res.openai.azure.com/openai/v1", api_key: nil, auth_token: "token")
      other = AzureSpec.provider("https://other.openai.azure.com")

      key.account_identity.should eq(token.account_identity)
      key.account_identity.should_not be_nil
      other.account_identity.should_not eq(key.account_identity)
    end
  end

  describe "#headers" do
    it "sends a key to a serverless endpoint as a bearer token" do
      AzureSpec.provider("https://rerank.eastus.models.ai.azure.com/v2/rerank").headers
        .should eq({"Authorization" => "Bearer azure-key"})
    end
  end

  describe "protocol routing" do
    it "reranks with Cohere and reads documents with Mistral" do
      provider = AzureSpec.provider

      provider.protocol_for(AzureSpec.model("Cohere-rerank-v4.0-fast"), request("rerank"))
        .should eq(CrystalLLM::Providers::Azure::Cohere)
      provider.protocol_for(AzureSpec.model("mistral-document-ai-2505"), request("ocr"))
        .should eq(CrystalLLM::Providers::Azure::Mistral)
      provider.protocol_for(nil, request("rerank")).should eq(CrystalLLM::Providers::Azure::Cohere)
    end

    it "embeds with Cohere only for the Cohere deployments it knows" do
      provider = AzureSpec.provider

      %w[Cohere-embed-v3-english Cohere-embed-v3-multilingual embed-v-4-0].each do |id|
        provider.protocol_for(AzureSpec.model(id), request("embed")).should eq(CrystalLLM::Providers::Azure::Cohere)
      end
      provider.protocol_for(AzureSpec.model("text-embedding-3-small"), request("embed"))
        .should eq(provider.protocols["chat_completions"])
    end

    it "judges with Decisions, whatever protocol chat is configured to" do
      provider = AzureSpec.provider(protocol: "responses")

      provider.spec_resolve_protocol(nil, AzureSpec.model("gpt-6-luna"), request("judge"))
        .should eq(CrystalLLM::Providers::Azure::Decisions)
      provider.spec_resolve_protocol(nil, AzureSpec.model("gpt-4o"), request)
        .should eq(CrystalLLM::Providers::Azure::Responses)
    end
  end

  describe "Chat Completions" do
    it "always sends max_completion_tokens" do
      %w[gpt-3.5-turbo gpt-4o-mini gpt-5.1 o4-mini ft:gpt-5.1:acme::abc123 prod-reasoner].each do |id|
        model = AzureSpec.model(id)
        payload = AzureSpec.chat_completions(model: model).render_payload([AzureSpec.user("Hi")],
          tools: AzureSpec.tools, temperature: nil, model: model, max_output_tokens: 1000_i64)

        payload.keys.select(&.starts_with?("max_")).should eq(%w[max_completion_tokens])
      end
    end

    it "maps original resolution to original image detail" do
      image = CrystalLLM::Attachment.new(AzureSpec.image_path, resolution: "original")

      formatted = AzureSpec.chat_completions.render_content("Read the small print", [image]).as(Array(JSON::Any))

      formatted[1]["image_url"]["detail"].should eq("original")
    end
  end

  describe "Responses" do
    it "maps original resolution to original image detail" do
      image = CrystalLLM::Attachment.new(AzureSpec.image_path, resolution: "original")
      protocol = AzureSpec::Responses.new(AzureSpec.provider)

      formatted = protocol.probe_render_content("Read the small print", [image]).as(Array(JSON::Any))

      formatted[1]["detail"].should eq("original")
    end

    it "passes document URLs through as input_file file_url parts" do
      handler = ->(context : HTTP::Server::Context, _count : Int32) do
        context.response.content_type = "application/pdf"
        context.response.print("%PDF-1.4")
      end
      TransportSpec.with_server(handler) do |base, requests|
        url = "#{base}/signed/report.pdf?signature=abc"
        document = CrystalLLM::Attachment.new(url, filename: "report.pdf", mime_type: "application/pdf")
        protocol = AzureSpec::Responses.new(AzureSpec.provider)

        formatted = protocol.probe_render_content("Summarize this file", [document]).as(Array(JSON::Any))

        formatted[1].should eq(AzureSpec.json({type: "input_file", file_url: url}))
        requests.should be_empty
      end
    end

    it "does not enable OpenAI token counting" do
      AzureSpec.with_server(FakeLLM.json({input_tokens: 42})) do |base, requests|
        protocol = CrystalLLM::Providers::Azure::Responses.new(AzureSpec.provider(base), AzureSpec.model("gpt-6-luna"))

        expect_raises(CrystalLLM::Error, "Azure doesn't support token counting") do
          protocol.count_tokens([] of CrystalLLM::Message, tools: AzureSpec.tools)
        end
        requests.should be_empty
      end
    end

    it "uploads files for the assistants purpose" do
      protocol = AzureSpec::Responses.new(AzureSpec.provider)

      protocol.probe_provider_file_upload_options(CrystalLLM::Attachment.new(AzureSpec.image_path))
        .should eq(AzureSpec.json({purpose: "assistants"}).as_h)
      protocol.document_urls?.should be_true
      protocol.web_search_sources?.should be_true
    end
  end

  describe "stream errors" do
    error_event = %(event: error\ndata: {"type":"error","error":{"type":"too_many_requests","code":"rate_limit_exceeded",) +
                  %("headers":{"x-ms-fe-error":"true"},"message":"Your requests to gpt-6-luna for gpt-6-luna in ) +
                  %(germanywestcentral have exceeded token rate limit.","param":null},"sequence_number":1}\n\n)
    failed_event = %(event: response.failed\ndata: {"type":"response.failed","response":{"object":"response",) +
                   %("status":"failed","error":{"code":"rate_limit_exceeded","message":"Your requests to gpt-6-luna ) +
                   %(for gpt-6-luna in germanywestcentral have exceeded token rate limit."},"model":"gpt-6-luna",) +
                   %("output":[]},"sequence_number":2}\n\n)

    stream = ->(events : String) do
      reply = FakeLLM::Reply.new(body: events, content_type: "text/event-stream")
      AzureSpec.with_server(reply) do |base, _requests|
        provider = AzureSpec.provider(base)
        model = AzureSpec.model("gpt-6-luna")
        provider.complete([AzureSpec.user("Hello")], tools: AzureSpec.tools, temperature: nil, model: model) { |_chunk| }
      end
    end

    it "raises a rate limit that Azure reports in an error event" do
      expect_raises(CrystalLLM::RateLimitError, /exceeded token rate limit/) { stream.call(error_event + failed_event) }
    end

    it "raises a rate limit that a failed response reports" do
      expect_raises(CrystalLLM::RateLimitError, /exceeded token rate limit/) { stream.call(failed_event) }
    end
  end
end
