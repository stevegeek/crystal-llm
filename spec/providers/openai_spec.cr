# ported from spec/ruby_llm/providers/openai_spec.rb and openai_batches_spec.rb
# @ ruby_llm 2.3.0.

require "../spec_helper"
require "../support/openai_provider"

private def provider : CrystalLLM::Providers::OpenAI
  OpenAISpec.provider
end

private def response_with(headers : Hash(String, String)) : CrystalLLM::Transport::Response
  built = HTTP::Headers.new
  headers.each { |name, value| built[name] = value }
  CrystalLLM::Transport::Response.new(status: 429, headers: built)
end

private def request(operation : String? = nil) : CrystalLLM::Provider::Request
  CrystalLLM::Provider::Request.new(operation: operation)
end

private def batch_request(payload : String, model : String = "gpt-4o") : CrystalLLM::Protocol::Payload
  JSON.parse(%({"custom_id": "0", "model": #{model.to_json}, "payload": #{payload}})).as_h
end

private UPLOADED = FakeLLM.json({id: "file_123", filename: "crystal_llm_batch.jsonl", bytes: 10, purpose: "batch"})

describe CrystalLLM::Providers::OpenAI do
  describe "registration" do
    it "registers its protocols, responses first" do
      CrystalLLM::Providers::OpenAI.protocols.keys
        .should eq(%w[responses chat_completions embeddings files vector_stores voices decisions rerank])
      CrystalLLM::Providers::OpenAI.default_protocol.should eq("responses")
      (CrystalLLM::Providers::OpenAI.protocols["chat_completions"] <= CrystalLLM::Protocols::ChatCompletions)
        .should be_true
      CrystalLLM::Providers::OpenAI.protocols["rerank"].should eq(CrystalLLM::Providers::OpenAI::Rerank)
    end

    it "registers as openai" do
      CrystalLLM::Provider.register(:openai, CrystalLLM::Providers::OpenAI)

      CrystalLLM::Provider.resolve(:openai).should eq(CrystalLLM::Providers::OpenAI)
      CrystalLLM::Providers::OpenAI.slug.should eq("openai")
      CrystalLLM::Providers::OpenAI.display_name.should eq("OpenAI")
    end

    it "declares its configuration" do
      CrystalLLM::Providers::OpenAI.configuration_options.should eq(
        %w[openai_api_key openai_api_base openai_organization_id openai_project_id openai_use_system_role])
      CrystalLLM::Providers::OpenAI.configuration_requirements.should eq(%w[openai_api_key])
      CrystalLLM::Providers::OpenAI.configured?(CrystalLLM::Configuration.new).should be_false
      CrystalLLM::Providers::OpenAI.configured?(OpenAISpec.config).should be_true
      CrystalLLM::Providers::OpenAI.models_dev_provider_ids.should eq(%w[openai])
    end

    it "refuses to start without a key" do
      expect_raises(CrystalLLM::ConfigurationError, /openai_api_key/) do
        CrystalLLM::Providers::OpenAI.new(CrystalLLM::Configuration.new)
      end
    end
  end

  describe "#api_base" do
    it "defaults to OpenAI's API" do
      provider.api_base.should eq("https://api.openai.com/v1")
    end

    it "takes a configured base" do
      OpenAISpec.provider(OpenAISpec.config("http://localhost:8080/v1")).api_base.should eq("http://localhost:8080/v1")
    end

    it "rejects a base that ends in an endpoint path" do
      %w[chat/completions completions responses embeddings].each do |path|
        expect_raises(CrystalLLM::ConfigurationError, /openai_api_base should look like .*without \/#{path}/) do
          OpenAISpec.provider(OpenAISpec.config("http://localhost:8080/v1/#{path}"))
        end
      end
    end
  end

  describe "#headers" do
    it "authenticates with the key alone" do
      provider.headers.should eq({"Authorization" => "Bearer test-key"})
    end

    it "names the organization and the project when configured" do
      config = OpenAISpec.config
      config.openai_organization_id = "org-1"
      config.openai_project_id = "proj-1"

      OpenAISpec.provider(config).headers.should eq({"Authorization" => "Bearer test-key",
                                                     "OpenAI-Organization" => "org-1", "OpenAI-Project" => "proj-1"})
    end
  end

  describe "#account_identity" do
    it "changes with the base, the key, the organization, and the project" do
      other_key = OpenAISpec.config
      other_key.openai_api_key = "other-key"
      other_project = OpenAISpec.config
      other_project.openai_project_id = "proj-1"

      identity = provider.account_identity.not_nil!
      identity.should eq(provider.account_identity)
      identity.should_not contain("test-key")
      identity.should_not eq(OpenAISpec.provider(other_key).account_identity)
      identity.should_not eq(OpenAISpec.provider(other_project).account_identity)
      identity.should_not eq(OpenAISpec.provider(OpenAISpec.config("http://localhost:8080/v1")).account_identity)
    end
  end

  describe "#protocol_for" do
    it "sends audio models to Chat Completions" do
      provider.protocol_for(OpenAISpec.model("gpt-audio-mini"), request)
        .should eq(provider.protocols["chat_completions"])
    end

    it "routes search models and their snapshots to Chat Completions" do
      %w[gpt-5-search-api gpt-5-search-api-2025-10-14].each do |id|
        provider.protocol_for(OpenAISpec.model(id), request).should eq(provider.protocols["chat_completions"])
      end
    end

    it "routes audio and realtime models to Chat Completions" do
      %w[gpt-4o-audio-preview gpt-realtime].each do |id|
        provider.protocol_for(OpenAISpec.model(id), request).should eq(provider.protocols["chat_completions"])
      end
    end

    it "keeps ordinary chat models on Responses" do
      provider.protocol_for(OpenAISpec.model("gpt-5.1"), request).should eq(provider.protocols["responses"])
      provider.protocol_for(nil, request).should eq(provider.protocols["responses"])
    end

    it "honours the configured protocol" do
      config = OpenAISpec.config
      config.openai_protocol = "chat_completions"

      OpenAISpec.with_base([FakeLLM.json({choices: [{message: {content: "Hi"}}]})]) do |base, requests|
        config.openai_api_base = "#{base}/v1"
        OpenAISpec.provider(config).complete([OpenAISpec.user("Hi")], tools: OpenAISpec.tools, temperature: nil,
          model: OpenAISpec.model("gpt-5.1"))

        requests.first.resource.should eq("/v1/chat/completions")
      end
    end
  end

  describe "#original_image_detail?" do
    it "sends original images as such" do
      provider.original_image_detail?.should be_true
    end
  end

  describe "#retry_delay" do
    it "parses duration-formatted reset headers" do
      provider.retry_delay(response_with({"x-ratelimit-reset-requests" => "6m0s"})).should eq(360.0)
    end

    it "parses fractional seconds" do
      provider.retry_delay(response_with({"x-ratelimit-reset-requests" => "7.66s"})).should eq(7.66)
    end

    it "parses milliseconds" do
      provider.retry_delay(response_with({"x-ratelimit-reset-tokens" => "76ms"})).should eq(0.076)
    end

    it "parses hours" do
      provider.retry_delay(response_with({"x-ratelimit-reset-tokens" => "1h2m3s"})).should eq(3723.0)
    end

    it "returns the longer wait when both limits are hit" do
      response = response_with({"x-ratelimit-reset-requests" => "1s", "x-ratelimit-reset-tokens" => "2m30s"})

      provider.retry_delay(response).should eq(150.0)
    end

    it "returns nil without rate limit headers" do
      provider.retry_delay(response_with({} of String => String)).should be_nil
    end

    it "returns nil for unparseable values" do
      provider.retry_delay(response_with({"x-ratelimit-reset-requests" => "soon"})).should be_nil
    end

    it "returns nil when a duration contains trailing text" do
      provider.retry_delay(response_with({"x-ratelimit-reset-requests" => "1s later"})).should be_nil
    end

    it "returns nil when the response has no headers" do
      provider.retry_delay(CrystalLLM::Transport::Response.new(status: 429)).should be_nil
    end
  end

  describe ".capabilities" do
    it "adds the capabilities model catalogs leave out" do
      augmenter = CrystalLLM::Providers::OpenAI.capabilities.not_nil!
      modalities = {} of String => JSON::Any

      augmenter.augment(%w[streaming], model_id: "gpt-5-codex", modalities: modalities)
        .should eq(%w[streaming function_calling structured_output vision reasoning tool_choice parallel_tool_calls])
      augmenter.augment(%w[streaming], model_id: "gpt-4o-search-preview", modalities: modalities)
        .should eq(%w[streaming structured_output citations])
      augmenter.augment([] of String, model_id: "whisper-1", modalities: modalities).should eq(%w[transcription])
      augmenter.augment([] of String, model_id: "gpt-6-luna", modalities: modalities).should eq(%w[judgment])
      augmenter.augment(%w[function_calling], model_id: "gpt-5.1", modalities: modalities)
        .should eq(%w[function_calling tool_choice parallel_tool_calls])
      augmenter.augment(%w[streaming], model_id: nil, modalities: modalities).should eq(%w[streaming])
    end
  end

  describe ".models_dev_alias" do
    it "builds a snapshot from the models.dev entry of its base model" do
      base = CrystalLLM::Model.build(id: "gpt-4", name: "GPT-4", provider: "openai", context_window: 8192)
      index = {"openai:gpt-4" => base}

      snapshot = CrystalLLM::Providers::OpenAI.models_dev_alias("gpt-4-0613", index).not_nil!

      snapshot.id.should eq("gpt-4-0613")
      snapshot.name.should eq("GPT-4")
      snapshot.context_window.should eq(8192)
    end

    it "builds a dated snapshot when the date is the base model's release date" do
      base = CrystalLLM::Model.build(id: "gpt-5.1", name: "GPT-5.1", provider: "openai",
        created_at: Time.utc(2025, 11, 13))
      index = {"openai:gpt-5.1" => base}

      CrystalLLM::Providers::OpenAI.models_dev_alias("gpt-5.1-2025-11-13", index).not_nil!.id
        .should eq("gpt-5.1-2025-11-13")
      CrystalLLM::Providers::OpenAI.models_dev_alias("gpt-5.1-2025-12-01", index).should be_nil
      CrystalLLM::Providers::OpenAI.models_dev_alias("gpt-9-2025-11-13", index).should be_nil
      CrystalLLM::Providers::OpenAI.models_dev_alias("gpt-5.1", index).should be_nil
    end
  end

  describe "#batch_cost_multiplier" do
    it "halves the standard price" do
      provider.batch_cost_multiplier(model: OpenAISpec.model, component: CrystalLLM::Cost::Component::Input)
        .should eq(0.5)
    end
  end

  describe "#create_batch" do
    it "sends a Chat Completions payload through the chat_completions protocol" do
      OpenAISpec.with_server(UPLOADED, FakeLLM.json({id: "batch_1", status: "validating"})) do |provider, requests|
        batch = provider.create_batch([batch_request(%({"model": "gpt-4o", "messages": []}))])

        batch["batch_protocol"].should eq("chat_completions")
        JSON.parse(requests[1].body)["endpoint"].should eq("/v1/chat/completions")
      end
    end

    it "sends a Responses payload through the responses protocol, whatever protocol chats are set to" do
      OpenAISpec.with_server(UPLOADED, FakeLLM.json({id: "batch_1", status: "validating"})) do |provider, requests|
        provider.config.openai_protocol = "chat_completions"
        batch = provider.create_batch([
          batch_request(%({"model": "gpt-5.6-luna", "input": [{"role": "user", "content": "hi"}]})),
        ])

        batch["batch_protocol"].should eq("responses")
        JSON.parse(requests[1].body)["endpoint"].should eq("/v1/responses")
      end
    end

    it "sends an embeddings payload through the embeddings protocol" do
      OpenAISpec.with_server(UPLOADED, FakeLLM.json({id: "batch_1", status: "validating"})) do |provider, requests|
        text = provider.create_batch([batch_request(%({"model": "text-embedding-3-small", "input": "hi"}))])
        list = provider.create_batch([batch_request(%({"model": "text-embedding-3-small", "input": ["hi", "ho"]}))])

        text["batch_protocol"].should eq("embeddings")
        list["batch_protocol"].should eq("embeddings")
        JSON.parse(requests[1].body)["endpoint"].should eq("/v1/embeddings")
      end
    end

    it "refuses a payload it cannot route" do
      expect_raises(CrystalLLM::Error, "openai batch requests only support chat, responses, or embedding payloads") do
        provider.create_batch([batch_request(%({"prompt": "hi"}))])
      end
    end

    it "refuses requests for more than one endpoint" do
      expect_raises(CrystalLLM::Error, "openai batch requests must target one endpoint per submission") do
        provider.create_batch([batch_request(%({"messages": []})), batch_request(%({"input": "hi"}))])
      end
    end
  end

  describe "#find_batch" do
    it "names the protocol of the batch's endpoint, in either spelling" do
      {"/v1/chat/completions" => "chat_completions", "chat/completions" => "chat_completions",
       "/v1/embeddings" => "embeddings", "embeddings" => "embeddings",
       "/v1/responses" => "responses", "responses" => "responses"}.each do |endpoint, name|
        OpenAISpec.with_server(FakeLLM.json({id: "batch_1", status: "completed", endpoint: endpoint})) do |provider, _|
          provider.find_batch("batch_1")["batch_protocol"].should eq(name)
        end
      end
    end

    it "names no protocol for an endpoint it does not know" do
      OpenAISpec.with_server(FakeLLM.json({id: "batch_1", status: "completed", endpoint: "/v1/moderations"})) do |provider, _|
        provider.find_batch("batch_1").has_key?("batch_protocol").should be_false
      end
      OpenAISpec.with_server(FakeLLM.json({id: "batch_1", status: "completed"})) do |provider, _|
        provider.find_batch("batch_1").has_key?("batch_protocol").should be_false
      end
    end
  end

  describe "#batch_results" do
    it "reads the protocol out of the stored endpoint" do
      line = {custom_id: "0", response: {status_code: 200, body: {
        model: "gpt-4o", choices: [{message: {role: "assistant", content: "Hello"}}],
      }}}.to_json
      stored = FakeLLM.json({id: "batch_1", status: "completed", endpoint: "/v1/chat/completions",
                             output_file_id: "file_out"})
      replies = [stored, stored, FakeLLM::Reply.new(body: line, content_type: "application/jsonl")]

      OpenAISpec.with_server(replies) do |provider, requests|
        results = provider.batch_results("batch_1")

        results.first.result.as(CrystalLLM::Message).content.should eq("Hello")
        requests.map(&.resource).should eq(%w[/v1/batches/batch_1 /v1/batches/batch_1 /v1/files/file_out/content])
      end
    end

    it "falls back to the default protocol when the endpoint is unknown" do
      line = {custom_id: "0", response: {status_code: 200, body: {
        model: "gpt-5.6-luna", status: "completed",
        output: [{type: "message", role: "assistant", content: [{type: "output_text", text: "Hello"}]}],
      }}}.to_json
      stored = FakeLLM.json({id: "batch_1", status: "completed", endpoint: "/v1/moderations",
                             output_file_id: "file_out"})

      OpenAISpec.with_server([stored, stored, FakeLLM::Reply.new(body: line, content_type: "application/jsonl")]) do |provider, _|
        results = provider.batch_results("batch_1")

        results.first.result.as(CrystalLLM::Message).content.should eq("Hello")
      end
    end

    it "uses the protocol it is given without looking the batch up" do
      line = {custom_id: "0", response: {status_code: 200, body: {
        model: "text-embedding-3-small", data: [{index: 0, embedding: [0.5]}],
      }}}.to_json
      replies = [FakeLLM.json({id: "batch_1", status: "completed", output_file_id: "file_out"}),
                 FakeLLM::Reply.new(body: line, content_type: "application/jsonl")]

      OpenAISpec.with_server(replies) do |provider, requests|
        results = provider.batch_results("batch_1", batch_protocol: "embeddings")

        results.first.result.as(CrystalLLM::Embedding).vectors.should eq([0.5])
        requests.size.should eq(2)
      end
    end
  end

  describe "an account out of quota" do
    message = "You exceeded your current quota, please check your plan and billing details."

    it "raises PaymentRequiredError without retrying" do
      reply = FakeLLM.json({error: {message: message, type: "insufficient_quota", param: nil,
                                    code: "insufficient_quota"}}, status: 429)
      OpenAISpec.with_server(reply) do |provider, requests|
        error = expect_raises(CrystalLLM::PaymentRequiredError) do
          provider.complete([OpenAISpec.user("Hi")], tools: OpenAISpec.tools, temperature: nil, model: OpenAISpec.model)
        end

        error.error_code.should eq("insufficient_quota")
        requests.size.should eq(1)
      end
    end

    it "raises PaymentRequiredError for a stream error event" do
      event = {type: "error", code: "insufficient_quota", message: message}
      reply = FakeLLM::Reply.new(body: "event: error\ndata: #{event.to_json}\n\n", content_type: "text/event-stream")
      OpenAISpec.with_server(reply) do |provider, requests|
        expect_raises(CrystalLLM::PaymentRequiredError) do
          provider.complete([OpenAISpec.user("Hi")], tools: OpenAISpec.tools, temperature: nil,
            model: OpenAISpec.model) { }
        end
        requests.size.should eq(1)
      end
    end
  end
end
