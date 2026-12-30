# ported from spec/ruby_llm/providers/vertexai_spec.rb @ ruby_llm 2.3.0. The
# requests go to a local server, which also answers the OAuth token exchange.

require "../spec_helper"
require "../support/vertexai_provider"

private alias VertexAI = CrystalLLM::Providers::VertexAI

private def bare_config(location : String = "us-central1", api_base : String? = nil) : CrystalLLM::Configuration
  config = CrystalLLM::Configuration.new
  config.vertexai_project_id = "test-project"
  config.vertexai_location = location
  config.vertexai_api_base = api_base
  config
end

private def bare_provider(location : String = "us-central1", api_base : String? = nil) : VertexAI
  VertexAI.new(bare_config(location, api_base))
end

private def no_request : CrystalLLM::Provider::Request
  CrystalLLM::Provider::Request.new
end

# Answers the first request with a 503 and the second with {}, recording the
# Authorization header each one carried.
private def authorizations_across_a_retry(sent : Array(String)) : VertexSpec::Handler
  ->(context : HTTP::Server::Context, request : TransportSpec::Request) do
    sent << request.headers["Authorization"]
    if sent.size == 1
      VertexSpec.reply(context, %({"error":{"message":"unavailable"}}), 503)
    else
      VertexSpec.reply(context, "{}")
    end
  end
end

private def entry(publisher : String, name : String, *, actions : Array(String) = [] of String,
                  launch_stage : String = "GA") : JSON::Any
  JSON.parse({
    name:             "publishers/#{publisher}/models/#{name}",
    versionId:        "001",
    launchStage:      launch_stage,
    supportedActions: actions.to_h { |action| {action, {} of String => String} },
  }.to_json)
end

# A catalog server: each publisher lists *catalogs*' entries for it, the rest
# nothing; a publisher in *failures* answers with that status and message.
private def catalog_handler(catalogs : Hash(String, Array(JSON::Any)),
                            failures : Hash(String, {Int32, String}) = {} of String => {Int32, String}) : VertexSpec::Handler
  ->(context : HTTP::Server::Context, request : TransportSpec::Request) do
    publisher = VertexSpec.path(request)[/publishers\/([^\/]+)\/models/, 1]
    if failure = failures[publisher]?
      VertexSpec.reply(context, {error: {code: failure[0], message: failure[1]}}, failure[0])
    else
      VertexSpec.reply(context, {publisherModels: catalogs[publisher]? || [] of JSON::Any})
    end
  end
end

private def listed_ids(catalogs : Hash(String, Array(JSON::Any))) : Array(String)
  ids = [] of String
  VertexSpec.with_server(catalog_handler(catalogs)) { |provider, _| ids = provider.list_models.map(&.id) }
  ids
end

private def job_handler(model_path : String) : VertexSpec::Handler
  ->(context : HTTP::Server::Context, _request : TransportSpec::Request) do
    VertexSpec.reply(context, {name: "projects/test/locations/us-central1/batchPredictionJobs/123",
                               state: "JOB_STATE_SUCCEEDED", model: model_path})
  end
end

private def batch_protocol_of(model_path : String?) : String?
  name = nil
  handler = ->(context : HTTP::Server::Context, _request : TransportSpec::Request) do
    VertexSpec.reply(context, {name: "projects/p/locations/l/batchPredictionJobs/1", state: "JOB_STATE_RUNNING",
                               model: model_path})
  end
  VertexSpec.with_server(handler) do |provider, _|
    name = CrystalLLM::Support::JSONValue.string?(provider.find_batch("1")["batch_protocol"]?)
  end
  name
end

private def batch_request(model : String, payload = {messages: [] of String}) : CrystalLLM::Protocol::Payload
  CrystalLLM::Support::JSONValue.object(custom_id: "0", model: model, payload: payload)
end

# The Meta protocol with the private setting its example reads.
private class MuseProtocol < VertexAI::Meta
  def uploads_large_files? : Bool
    auto_upload_large_files?
  end
end

private def muse_protocol : MuseProtocol
  MuseProtocol.new(bare_provider("global"), VertexSpec.model("muse-ember-1.1", max_output_tokens: 4096))
end

describe CrystalLLM::Providers::VertexAI do
  describe "request signing" do
    it "signs a retried request with the token current when the retry is sent" do
      sent = [] of String
      VertexSpec.with_server(authorizations_across_a_retry(sent), "global") do |provider, _|
        VertexSpec.tokens = %w[first second refreshed]
        VertexSpec.token_lifetime = 30
        provider.connection.post("models", CrystalLLM::Protocol::Payload.new)
      end

      # Each attempt asks for the token again (it expires within a minute),
      # and goes out with the one current then.
      sent.should eq(["Bearer second", "Bearer refreshed"])
    end

    it "sends each project its own ranking header over a shared connection" do
      handler = ->(context : HTTP::Server::Context, _request : TransportSpec::Request) do
        VertexSpec.reply(context, {records: [] of String})
      end
      VertexSpec.with_base(handler) do |base, requests|
        providers = %w[project-a project-b].map do |project|
          config = VertexSpec.config(base)
          config.vertexai_project_id = project
          config.vertexai_ranking_api_base = "#{base}/discovery/v1"
          VertexSpec.provider(config)
        end

        providers.each(&.ranking_connection.post("rank", CrystalLLM::Protocol::Payload.new))

        providers[1].ranking_connection.connection.should be(providers[0].ranking_connection.connection)
        requests.select { |request| VertexSpec.path(request).ends_with?("/rank") }
          .map(&.headers["X-Goog-User-Project"]).should eq(%w[project-a project-b])
      end
    end

    it "signs a retried ranking request with the token current when the retry is sent" do
      sent = [] of String
      VertexSpec.with_server(authorizations_across_a_retry(sent), "global") do |provider, requests, base|
        provider.config.vertexai_ranking_api_base = "#{base}/discovery/v1"
        VertexSpec.tokens = %w[first second refreshed]
        VertexSpec.token_lifetime = 30
        provider.ranking_connection.post("rank", CrystalLLM::Protocol::Payload.new)
        requests.map { |request| VertexSpec.path(request) }.should eq(["/discovery/v1/rank"] * 2)
      end

      sent.should eq(["Bearer second", "Bearer refreshed"])
    end

    it "signs a retried catalog request in another location with the token current when the retry is sent" do
      sent = [] of String
      VertexSpec.with_server(authorizations_across_a_retry(sent), "global") do |provider, requests, base|
        provider.config.vertexai_api_base = nil
        VertexSpec.hosts["https://us-central1-aiplatform.googleapis.com"] = "#{base}/us-central1"
        VertexSpec.tokens = %w[first second refreshed]
        VertexSpec.token_lifetime = 30
        provider.signed_connection(provider.api_base_for("us-central1")).get("publishers/google/models")
        requests.map { |request| VertexSpec.path(request) }
          .should eq(["/us-central1/v1beta1/publishers/google/models"] * 2)
      end

      sent.should eq(["Bearer second", "Bearer refreshed"])
    end
  end

  describe "#api_base" do
    %w[eu us].each do |multi_region|
      it "uses the #{multi_region} multi-region endpoint" do
        bare_provider(multi_region).api_base.should eq("https://aiplatform.#{multi_region}.rep.googleapis.com/v1beta1")
      end
    end

    it "uses the api_base without location prefix when location is global" do
      bare_provider("global").api_base.should eq("https://aiplatform.googleapis.com/v1beta1")
    end

    it "uses the api_base with location prefix when location is not global" do
      bare_provider("us-central1").api_base.should eq("https://us-central1-aiplatform.googleapis.com/v1beta1")
    end

    it "uses the custom API URL when vertexai_api_base is set" do
      bare_provider("us-central1", "https://vertex-proxy.example.com/v1beta1").api_base
        .should eq("https://vertex-proxy.example.com/v1beta1")
    end

    it "refuses a custom API URL that names an endpoint" do
      expect_raises(CrystalLLM::ConfigurationError, /without \/projects/) do
        bare_provider("us-central1", "https://vertex-proxy.example.com/v1beta1/projects/p")
      end
    end
  end

  describe "#render_payload" do
    it "formats tool responses with a Vertex AI content role" do
      model = VertexSpec.model("gemini-3.1-flash-lite-preview")
      call = CrystalLLM::ToolCall.new(id: "call_1", name: "weather")
      messages = [
        VertexSpec.user("What is the weather?"),
        CrystalLLM::Message.new(role: "assistant", content: "", tool_calls: {"call_1" => call}),
        CrystalLLM::Message.new(role: "tool", content: "Sunny", tool_call_id: "call_1"),
      ]

      protocol = VertexAI::Gemini.new(bare_provider, model)
      payload = JSON::Any.new(protocol.render_payload(messages, tools: VertexSpec.tools, temperature: nil, model: model))

      payload.dig("contents", 2, "role").should eq("user")
      payload.dig("contents", 2, "parts", 0, "functionResponse", "name").should eq("weather")
    end
  end

  describe "#protocol_for" do
    it "routes claude models to the Anthropic protocol" do
      provider = bare_provider
      provider.protocol_for(VertexSpec.model("claude-haiku-4-5"), no_request).should eq(provider.protocols["anthropic"])
    end

    it "routes mistral models to the Mistral protocol" do
      provider = bare_provider
      %w[mistral-small-2503 ministral-3 codestral-2].each do |id|
        provider.protocol_for(VertexSpec.model(id), no_request).should eq(VertexAI::Mistral)
      end
    end

    it "routes Muse models to the Meta Responses protocol" do
      provider = bare_provider
      %w[muse-ember-1.1 muse-spark-1.3].each do |id|
        provider.protocol_for(VertexSpec.model(id), no_request).should eq(VertexAI::Meta)
      end
    end

    it "routes publisher-prefixed MaaS models to the Chat Completions protocol" do
      provider = bare_provider
      %w[meta/llama-3.3-70b-instruct-maas google/gemma-4-26b-a4b-it-maas].each do |id|
        provider.protocol_for(VertexSpec.model(id), no_request).should eq(provider.protocols["chat_completions"])
      end
    end

    it "routes google models to the Gemini protocol" do
      provider = bare_provider
      provider.protocol_for(VertexSpec.model("gemini-2.5-flash"), no_request).should eq(provider.protocols["gemini"])
    end

    it "routes reranking to Vertex AI Search and Chirp voices to Cloud Text-to-Speech" do
      provider = bare_provider
      rerank = CrystalLLM::Provider::Request.new(operation: "rerank")
      speak = CrystalLLM::Provider::Request.new(operation: "speak")

      provider.protocol_for(VertexSpec.model("semantic-ranker-default-004"), rerank)
        .should eq(CrystalLLM::Protocols::VertexAI::Ranking)
      provider.protocol_for(VertexSpec.model("Chirp3-HD"), speak).should eq(CrystalLLM::Protocols::VertexAI::TextToSpeech)
      provider.protocol_for(VertexSpec.model("gemini-2.5-flash-tts"), speak).should eq(provider.protocols["gemini"])
    end
  end

  describe "#find_batch" do
    it "recovers the Anthropic batch parser from the stored model path" do
      model_path = "projects/test/locations/us-central1/publishers/anthropic/models/claude-haiku-4-5"
      VertexSpec.with_server(job_handler(model_path)) do |provider, requests|
        batch = provider.find_batch("123")

        batch["batch_protocol"].should eq("anthropic")
        provider.protocols["anthropic"].should eq(VertexAI::AnthropicWithBatches)
        (VertexAI::AnthropicWithBatches < VertexAI::Anthropic).should be_true
        VertexSpec.path(requests.first)
          .should eq("/v1beta1/projects/test-project/locations/us-central1/batchPredictionJobs/123")
      end
    end
  end

  describe "#list_models" do
    it "lists directly served models by bare name and MaaS models by publisher-prefixed name" do
      ids = listed_ids({
        "google" => [entry("google", "gemini-3.5-flash"), entry("google", "gemma-4-26b-a4b-it-maas"),
                     entry("google", "text-embedding-005"), entry("google", "veo-3.1-generate-001")],
        "anthropic" => [entry("anthropic", "claude-haiku-4-5")],
        "mistralai" => [entry("mistralai", "mistral-medium-3")],
        "meta"      => [entry("meta", "llama-3.3-70b-instruct-maas")],
      })

      ids.should contain("gemini-3.5-flash")
      ids.should contain("text-embedding-005")
      ids.should contain("claude-haiku-4-5")
      ids.should contain("mistral-medium-3")
      ids.should contain("google/gemma-4-26b-a4b-it-maas")
      ids.should contain("meta/llama-3.3-70b-instruct-maas")
      ids.should_not contain("veo-3.1-generate-001")
      ids.should_not contain("llama-3.3-70b-instruct-maas")
    end

    it "excludes deploy-it-yourself models, however they are named" do
      ids = listed_ids({
        "google"    => [entry("google", "embeddinggemma", actions: %w[deploy multiDeployVertex])],
        "mistralai" => [entry("mistralai", "mistral-medium-3"),
                        entry("mistralai", "mistral-large-3", actions: %w[deploy multiDeployVertex]),
                        entry("mistralai", "codestral-2501-self-deploy", actions: %w[deploy multiDeployVertex])],
      })

      ids.should contain("mistral-medium-3")
      ids.should_not contain("embeddinggemma")
      ids.should_not contain("mistral-large-3")
      ids.should_not contain("codestral-2501-self-deploy")
    end

    it "lists only the chat, embedding, and music slice of Google's mixed catalog" do
      ids = listed_ids({
        "google" => [entry("google", "gemini-3.5-flash"), entry("google", "multimodalembedding"),
                     entry("google", "imagen-4.0-generate-001"), entry("google", "chirp-2"),
                     entry("google", "face-detector"), entry("google", "lyria-002")],
      })

      ids.should contain("gemini-3.5-flash")
      ids.should contain("multimodalembedding")
      ids.should contain("lyria-002")
      %w[imagen-4.0-generate-001 chirp-2 face-detector].each { |id| ids.should_not contain(id) }
    end

    it "lists Lyria as a music model" do
      catalogs = {"google" => [entry("google", "lyria-3-clip-preview"), entry("google", "lyria-002")]}
      VertexSpec.with_server(catalog_handler(catalogs)) do |provider, _|
        models = provider.list_models

        lyria = models.find! { |model| model.id == "lyria-3-clip-preview" }
        lyria.family.should eq("lyria")
        lyria.type.should eq("audio")
        lyria.capabilities.should be_empty
        lyria.modalities.input.should eq(%w[text image])
        lyria.modalities.output.should eq(%w[text audio])

        lyria2 = models.find! { |model| model.id == "lyria-002" }
        lyria2.modalities.input.should eq(%w[text])
        lyria2.modalities.output.should eq(%w[audio])
      end
    end

    it "gives publisher models a family and chat capabilities" do
      catalogs = {
        "anthropic"   => [entry("anthropic", "claude-haiku-4-5")],
        "deepseek-ai" => [entry("deepseek-ai", "deepseek-v3.2-maas"), entry("deepseek-ai", "deepseek-ocr-maas")],
      }
      VertexSpec.with_server(catalog_handler(catalogs)) do |provider, _|
        models = provider.list_models

        claude = models.find! { |model| model.id == "claude-haiku-4-5" }
        claude.family.should eq("claude-haiku")
        claude.capabilities.should contain("function_calling")

        ocr = models.find! { |model| model.id == "deepseek-ai/deepseek-ocr-maas" }
        ocr.family.should eq("deepseek")
        ocr.capabilities.should_not contain("function_calling")
      end
    end

    it "skips DEPRECATED models" do
      listed_ids({"anthropic" => [entry("anthropic", "claude-3-opus", launch_stage: "DEPRECATED")]})
        .should_not contain("claude-3-opus")
    end

    it "fails the fetch when a publisher fails rather than shipping a partial catalog" do
      handler = catalog_handler({"anthropic" => [entry("anthropic", "claude-sonnet-4-6")]},
        {"google" => {401, "token expired"}})
      VertexSpec.with_server(handler) do |provider, _|
        expect_raises(CrystalLLM::Error, /google .*token expired/) { provider.list_models }
      end
    end

    it "appends a known model only when the catalog did not already return it" do
      ids = listed_ids({"google" => [entry("google", "gemini-2.5-pro")]})

      ids.count("gemini-2.5-pro").should eq(1)
      ids.should contain("gemini-pro") # region-dependent id the catalog omits
      ids.should eq(ids.uniq)
    end

    it "asks every publisher for its catalog with the project to bill" do
      VertexSpec.with_server(catalog_handler({} of String => Array(JSON::Any))) do |provider, requests|
        provider.list_models

        requests.map { |request| VertexSpec.path(request) }
          .should eq(VertexAI::Models::PUBLISHERS.map { |publisher| "/v1beta1/publishers/#{publisher}/models" })
        requests.first.resource.should contain("pageSize=100")
        requests.first.headers["x-goog-user-project"].should eq("test-project")
        requests.first.headers["Authorization"].should eq("Bearer test-token")
      end
    end
  end

  it "counts a staged message on Gemini" do
    handler = ->(context : HTTP::Server::Context, _request : TransportSpec::Request) do
      TransportSpec.json(context, 200, %({"totalTokens": 8}))
    end
    VertexSpec.with_server(handler) do |provider, requests|
      count = provider.count_tokens([VertexSpec.user("What is the capital of France?")],
        model: VertexSpec.model("gemini-2.5-flash"))

      count.should eq(8)
      VertexSpec.path(requests.first).should end_with("/publishers/google/models/gemini-2.5-flash:countTokens")
      VertexSpec.body(requests.first)["contents"][0]["parts"][0]["text"].should eq("What is the capital of France?")
    end
  end

  describe "Anthropic protocol dialect" do
    it "speaks to rawPredict under the anthropic publisher" do
      model = VertexSpec.model("claude-haiku-4-5", max_output_tokens: 4096)
      protocol = VertexAI::Anthropic.new(bare_provider("us-east5"), model)

      protocol.completion_url.should eq(
        "projects/test-project/locations/us-east5/publishers/anthropic/models/claude-haiku-4-5:rawPredict")
      protocol.stream_url.should eq(
        "projects/test-project/locations/us-east5/publishers/anthropic/models/claude-haiku-4-5:streamRawPredict")
    end

    it "swaps the model key for anthropic_version" do
      model = VertexSpec.model("claude-haiku-4-5", max_output_tokens: 4096)
      protocol = VertexAI::Anthropic.new(bare_provider("us-east5"), model)

      payload = protocol.render_payload([VertexSpec.user("hi")], tools: VertexSpec.tools, temperature: nil, model: model)

      payload.has_key?("model").should be_false
      payload["anthropic_version"].should eq("vertex-2023-10-16")
      payload["messages"][0]["role"].should eq("user")
    end

    it "sends a Claude conversation to rawPredict and reads the reply" do
      handler = ->(context : HTTP::Server::Context, _request : TransportSpec::Request) do
        VertexSpec.reply(context, {id: "msg_1", type: "message", role: "assistant", model: "claude-haiku-4-5",
                                   content: [{type: "text", text: "Hello"}], stop_reason: "end_turn",
                                   usage: {input_tokens: 3, output_tokens: 1}})
      end
      VertexSpec.with_server(handler, "us-east5") do |provider, requests|
        model = VertexSpec.model("claude-haiku-4-5", max_output_tokens: 4096)
        message = provider.complete([VertexSpec.user("hi")], tools: VertexSpec.tools, temperature: nil, model: model)

        message.content.should eq("Hello")
        VertexSpec.path(requests.first)
          .should eq("/v1beta1/projects/test-project/locations/us-east5/publishers/anthropic/models/claude-haiku-4-5:rawPredict")
        VertexSpec.body(requests.first)["anthropic_version"].should eq("vertex-2023-10-16")
        requests.first.headers["Authorization"].should eq("Bearer test-token")
      end
    end

    it "refuses to count Claude tokens, which Vertex AI does not offer" do
      model = VertexSpec.model("claude-haiku-4-5")
      expect_raises(CrystalLLM::Error, "VertexAI doesn't support token counting for Claude models") do
        bare_provider.count_tokens([VertexSpec.user("hi")], model: model)
      end
    end

    it "binds thinking blocks to their conversation" do
      protocol = VertexAI::Anthropic.new(bare_provider, VertexSpec.model("claude-haiku-4-5"))

      protocol.thinking_block_binding?.should be_true
    end
  end

  describe ".cache_write_input_multiplier" do
    it "prices one-hour Claude cache writes at twice the input price" do
      VertexAI.cache_write_input_multiplier("claude-haiku-4-5", "1h").should eq(2.0)
      VertexAI.cache_write_input_multiplier("gemini-2.5-flash", "1h").should be_nil
    end
  end

  describe "Mistral protocol dialect" do
    it "reuses the Mistral dialect" do
      (VertexAI::Mistral < CrystalLLM::Providers::Mistral::Chat).should be_true
    end

    it "speaks to rawPredict under the mistralai publisher" do
      model = VertexSpec.model("mistral-medium-3", max_output_tokens: 4096)
      protocol = VertexAI::Mistral.new(bare_provider, model)

      protocol.completion_url.should eq(
        "projects/test-project/locations/us-central1/publishers/mistralai/models/mistral-medium-3:rawPredict")
      protocol.stream_url.should eq(
        "projects/test-project/locations/us-central1/publishers/mistralai/models/mistral-medium-3:streamRawPredict")
      protocol.ocr_url.should eq(protocol.completion_url)
    end

    it "keeps the model key in the payload" do
      model = VertexSpec.model("mistral-medium-3", max_output_tokens: 4096)
      protocol = VertexAI::Mistral.new(bare_provider, model)

      payload = protocol.render_payload([VertexSpec.user("hi")], tools: VertexSpec.tools, temperature: nil, model: model)

      payload["model"].should eq("mistral-medium-3")
      payload["messages"][0]["role"].should eq("user")
    end
  end

  describe "Chat Completions protocol dialect" do
    it "speaks to the OpenAI-compatible endpoint" do
      model = VertexSpec.model("meta/llama-3.3-70b-instruct-maas", max_output_tokens: 4096)
      protocol = VertexAI::ChatCompletions.new(bare_provider, model)

      protocol.completion_url.should eq("projects/test-project/locations/us-central1/endpoints/openapi/chat/completions")
      protocol.stream_url.should eq(protocol.completion_url)
    end

    it "keeps the publisher-prefixed model in the payload" do
      model = VertexSpec.model("meta/llama-3.3-70b-instruct-maas", max_output_tokens: 4096)
      protocol = VertexAI::ChatCompletions.new(bare_provider, model)

      payload = protocol.render_payload([VertexSpec.user("hi")], tools: VertexSpec.tools, temperature: nil, model: model)

      payload["model"].should eq("meta/llama-3.3-70b-instruct-maas")
    end
  end

  describe "Meta Responses protocol dialect" do
    it "reuses the Meta Responses dialect" do
      (VertexAI::Meta < CrystalLLM::Providers::Meta::Responses).should be_true
    end

    it "speaks to the Responses API under the meta publisher" do
      protocol = muse_protocol

      protocol.completion_url.should eq("projects/test-project/locations/global/publishers/meta/v1/responses")
      protocol.stream_url.should eq(protocol.completion_url)
    end

    it "sends the bare model name, since the publisher is in the path" do
      model = VertexSpec.model("muse-ember-1.1", max_output_tokens: 4096)

      payload = muse_protocol.render_payload([VertexSpec.user("hi")], tools: VertexSpec.tools, temperature: nil,
        model: model)

      payload["model"].should eq("muse-ember-1.1")
      payload["input"][0]["role"].should eq("user")
    end

    it "leaves out the operations Vertex AI does not serve for Muse" do
      protocol = muse_protocol

      expect_raises(CrystalLLM::Error, /doesn't support token counting/) do
        protocol.count_tokens([VertexSpec.user("hi")], tools: VertexSpec.tools)
      end
      expect_raises(NotImplementedError) { protocol.transcription_url }
    end

    it "sends large documents inline instead of uploading them to Cloud Storage" do
      protocol = muse_protocol
      protocol.config.auto_upload_large_files = true

      bare_provider.files?.should be_true
      protocol.uploads_large_files?.should be_false
    end
  end

  describe "#protocol_for across publishers" do
    it "routes publisher-prefixed MaaS ids through the OpenAI-compatible endpoint" do
      provider = bare_provider("global")
      provider.protocol_for(VertexSpec.model("meta/llama-4-maverick-maas"), no_request)
        .should eq(provider.protocols["chat_completions"])
    end

    it "routes Claude through the Anthropic dialect" do
      provider = bare_provider("global")
      provider.protocol_for(VertexSpec.model("claude-haiku-4-5"), no_request).should eq(provider.protocols["anthropic"])
    end

    it "routes Mistral through the Mistral dialect" do
      bare_provider("global").protocol_for(VertexSpec.model("mistral-small-2503"), no_request).should eq(VertexAI::Mistral)
    end

    it "routes everything else through Gemini" do
      provider = bare_provider("global")
      provider.protocol_for(VertexSpec.model("gemini-2.5-flash"), no_request).should eq(provider.protocols["gemini"])
    end
  end

  describe "batch pricing" do
    it "uses half-price inference for Gemini and Claude batches" do
      %w[gemini-test claude-test].each do |id|
        model = CrystalLLM::Model.new(json_hash(%({"id": "#{id}", "name": "#{id}", "provider": "vertexai", "pricing":
          {"text_tokens": {"standard": {"input_per_million": 1, "output_per_million": 5}}}})))
        tokens = CrystalLLM::Tokens.new(input: 1_000, output: 2_000)

        bare_provider("global").batch_cost(tokens, model: model).total.not_nil!.should be_close(0.0055, 1e-12)
      end
    end
  end

  describe "batch protocol routing" do
    it "refuses a submission that mixes models" do
      requests = [batch_request("gemini-2.5-flash"), batch_request("claude-haiku-4-5")]

      expect_raises(CrystalLLM::Error, "vertexai batch requests must use one model per submission") do
        bare_provider("global").create_batch(requests)
      end
    end

    it "refuses a model with no batch support" do
      %w[mistral-small-2503 muse-ember-1.1].each do |model|
        expect_raises(CrystalLLM::Error, /currently support Gemini, Anthropic, and MaaS chat models/) do
          bare_provider("global").create_batch([batch_request(model)])
        end
      end
    end

    it "picks the protocol from the submitted model" do
      provider = bare_provider("global")

      # Each protocol refuses the request in its own words before anything is sent.
      expect_raises(CrystalLLM::ConfigurationError, /Set vertexai_batch_gcs_uri/) do
        provider.create_batch([batch_request("gemini-2.5-flash")])
      end
      expect_raises(CrystalLLM::ConfigurationError, /Anthropic batches require a regional/) do
        provider.create_batch([batch_request("claude-haiku-4-5")])
      end
      expect_raises(CrystalLLM::Error, "vertexai MaaS batch requests require chat completion payloads") do
        provider.create_batch([batch_request("meta/llama-4-maverick-maas", {input: "hi"})])
      end
    end

    it "reads the protocol back out of a batch model path" do
      batch_protocol_of("publishers/google/models/gemini-2.5-flash").should eq("gemini")
      batch_protocol_of("projects/p/locations/l/publishers/anthropic/models/claude").should eq("anthropic")
      batch_protocol_of("publishers/meta/models/llama-4-maverick-maas").should eq("chat_completions")
      batch_protocol_of("publishers/google/models/text-embedding-005").should eq("embedding_prediction")
      batch_protocol_of("publishers/mistralai/models/mistral-small").should be_nil
      batch_protocol_of(nil).should be_nil
    end
  end

  describe "#model_path" do
    it "builds the fully qualified publisher model path" do
      provider = bare_provider("global")

      provider.model_path("gemini-2.5-flash")
        .should eq("projects/test-project/locations/global/publishers/google/models/gemini-2.5-flash")
      provider.model_path("claude-haiku-4-5", publisher: "anthropic")
        .should eq("projects/test-project/locations/global/publishers/anthropic/models/claude-haiku-4-5")
    end
  end

  describe "class hooks" do
    it "turns Claude Sonnet 5.5 thinking off with a control of its own" do
      VertexAI.between_tools_off?("claude-sonnet-5-5").should be_true
      VertexAI.thinking_off_control("claude-sonnet-5-5").should eq({"enabled" => JSON::Any.new(false)})
      VertexAI.thinking_off_control("gemini-2.5-flash").should be_nil
    end

    it "reads the models.dev ids and names of Vertex AI" do
      VertexAI.models_dev_model_id("claude-haiku-4-5@20251001").should eq("claude-haiku-4-5")
      VertexAI.models_dev_provider_ids.should eq(%w[google-vertex])
      VertexAI.open_telemetry_name.should eq("gcp.vertex_ai")
      VertexAI.capabilities.should eq(VertexAI::Capabilities)
      VertexAI.configuration_requirements.should eq(%w[vertexai_project_id vertexai_location])
    end

    it "aliases a models.dev Gemini entry to Vertex AI" do
      gemini = CrystalLLM::Model.build(id: "gemini-2.5-flash", provider: "gemini", name: "Gemini 2.5 Flash")
      model = VertexAI.models_dev_alias("gemini-2.5-flash", {"gemini:gemini-2.5-flash" => gemini}).not_nil!

      model.provider.should eq("vertexai")
      model.name.should eq("Gemini 2.5 Flash")
      VertexAI.models_dev_alias("claude-haiku-4-5", {"gemini:gemini-2.5-flash" => gemini}).should be_nil
    end
  end

  describe "#batch_cost_multiplier" do
    it "halves batch prices except Gemini cache prices and MaaS models" do
      provider = bare_provider
      gemini = VertexSpec.model("gemini-2.5-flash")
      claude = VertexSpec.model("claude-haiku-4-5")
      maas = VertexSpec.model("meta/llama-4-maverick-maas")

      provider.batch_cost_multiplier(model: gemini, component: CrystalLLM::Cost::Component::Input).should eq(0.5)
      provider.batch_cost_multiplier(model: gemini, component: CrystalLLM::Cost::Component::CacheRead).should eq(1.0)
      provider.batch_cost_multiplier(model: claude, component: CrystalLLM::Cost::Component::CacheWrite).should eq(0.5)
      provider.batch_cost_multiplier(model: maas, component: CrystalLLM::Cost::Component::Input).should be_nil
    end
  end

  describe "#account_identity" do
    it "is the bucket uploads go to" do
      config = bare_config
      CrystalLLM::Providers::VertexAI.new(config).account_identity.should be_nil

      config.vertexai_batch_gcs_uri = "gs://bucket/prefix"
      CrystalLLM::Providers::VertexAI.new(config).account_identity
        .should eq(Digest::SHA256.hexdigest("gs://bucket/prefix"))
    end
  end

  describe "#headers" do
    it "turns refused credentials into an UnauthorizedError" do
      handler = ->(context : HTTP::Server::Context, _request : TransportSpec::Request) { VertexSpec.reply(context, "{}") }
      VertexSpec.with_base(handler) do |base, _|
        config = VertexSpec.config(base)
        config.vertexai_credentials = VertexSpec.service_account_key("#{base}/refused")

        expect_raises(CrystalLLM::UnauthorizedError, /Invalid Google Cloud credentials for Vertex AI/) do
          VertexSpec.provider(config).headers
        end
      end
    end
  end
end
