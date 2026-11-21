# ported from spec/ruby_llm/providers/vertexai/models_spec.rb @ ruby_llm 2.2.3. The
# catalogs are served by a local server.

require "../../spec_helper"
require "../../support/vertexai_provider"

# Reads the private helpers of the catalog.
private class VertexCatalog < CrystalLLM::Providers::VertexAI::Gemini
  def family(id : String) : String
    determine_model_family(id)
  end

  def served?(publisher : String, name : String) : Bool
    served_directly?(publisher, name)
  end

  def deployable(data : String) : Bool
    deployable?(JSON.parse(data))
  end

  def publisher_model(publisher : String, data : String) : CrystalLLM::Model?
    build_publisher_model(publisher, JSON.parse(data))
  end

  def capabilities_of(name : String) : Array(String)
    extract_capabilities(name)
  end

  def catalog_of(publisher : String) : Array(JSON::Any)
    catalog(publisher, @connection)
  end

  def connections : Hash(String, CrystalLLM::Transport::Connection)
    catalog_connections
  end
end

private def bare_provider(location : String = "us-east5", api_base : String? = nil) : CrystalLLM::Providers::VertexAI
  config = CrystalLLM::Configuration.new
  config.vertexai_project_id = "test-project"
  config.vertexai_location = location
  config.vertexai_api_base = api_base
  CrystalLLM::Providers::VertexAI.new(config)
end

private def catalog(provider = bare_provider) : VertexCatalog
  VertexCatalog.new(provider)
end

# A server answering each publisher's catalog: by *answers*, keyed by
# "<location>/<publisher>" (or "<publisher>" for any location), each a status
# and a body; the rest list nothing.
private def catalog_server(answers : Hash(String, {Int32, String})) : VertexSpec::Handler
  ->(context : HTTP::Server::Context, request : TransportSpec::Request) do
    path = VertexSpec.path(request)
    publisher = path[/publishers\/([^\/]+)\/models/, 1]
    location = path[/\A\/([^\/]+)\/v1beta1/, 1]?
    status, body = answers["#{location}/#{publisher}"]? || answers[publisher]? || {200, %({"publisherModels": []})}
    VertexSpec.reply(context, body, status)
  end
end

private def models_of(*names : String, version : String = "001") : {Int32, String}
  {200, {publisherModels: names.map { |name| {name: "publishers/google/models/#{name}", versionId: version} }}.to_json}
end

private def failure(message : String, status : Int32 = 500) : {Int32, String}
  {status, {error: {code: status, message: message}}.to_json}
end

# Lists the models of a server whose catalogs answer as *answers* say.
private def list_models(answers : Hash(String, {Int32, String})) : Array(CrystalLLM::Model)
  models = [] of CrystalLLM::Model
  VertexSpec.with_server(catalog_server(answers)) { |provider, _| models = provider.list_models }
  models
end

# Lists the models of a provider in global whose global and us-central1
# catalogs are both served locally.
private def list_across_locations(answers : Hash(String, {Int32, String})) : Array(CrystalLLM::Model)
  models = [] of CrystalLLM::Model
  VertexSpec.with_base(catalog_server(answers)) do |base, _|
    VertexSpec.hosts["https://aiplatform.googleapis.com"] = "#{base}/global"
    VertexSpec.hosts["https://us-central1-aiplatform.googleapis.com"] = "#{base}/us-central1"
    config = VertexSpec.config(base, "global")
    config.vertexai_api_base = nil
    models = VertexSpec.provider(config).list_models
  end
  models
end

describe CrystalLLM::Providers::VertexAI::Models do
  describe "#determine_model_family" do
    {
      "claude-haiku-4-5"                             => "claude-haiku",
      "claude-sonnet-4-5"                            => "claude-sonnet",
      "claude-opus-4-5"                              => "claude-opus",
      "claude-2"                                     => "claude",
      "meta/llama-4-maverick-17b-128e-instruct-maas" => "llama",
      "deepseek-ai/deepseek-v3.1-maas"               => "deepseek",
      "qwen/qwen3-coder-480b-a35b-instruct-maas"     => "qwen",
      "moonshotai/kimi-k2-thinking-maas"             => "kimi",
      "zai-org/glm-4.6-maas"                         => "glm",
      "openai/gpt-oss-120b-maas"                     => "gpt-oss",
      "google/gemma-3-27b-it"                        => "gemma",
      "codestral-2501"                               => "codestral",
      "mistral-small-2503"                           => "mistral",
      "ministral-3b"                                 => "mistral",
      "gemini-2.5-flash"                             => "gemini-2",
      "gemini-1.5-pro"                               => "gemini-1.5",
      "text-embedding-005"                           => "text-embedding",
      "chat-bison"                                   => "palm",
      "imagen-3.0-generate-002"                      => "gemini",
    }.each do |model_id, expected|
      it "groups #{model_id} under #{expected}" do
        catalog.family(model_id).should eq(expected)
      end
    end
  end

  describe "#served_directly?" do
    it "routes Google chat and embedding models by bare name" do
      catalog.served?("google", "gemini-2.5-flash").should be_true
      catalog.served?("google", "text-embedding-005").should be_true
      catalog.served?("google", "imagegeneration").should be_false
    end

    it "routes every Anthropic model by bare name" do
      catalog.served?("anthropic", "claude-haiku-4-5").should be_true
    end

    it "routes only the known Mistral models" do
      catalog.served?("mistralai", "mistral-small-2503").should be_true
      catalog.served?("mistralai", "not-a-mistral").should be_false
    end

    it "ignores publishers served only through the OpenAI-compatible endpoint" do
      catalog.served?("meta", "llama-4-maverick").should be_false
    end
  end

  describe "#deployable?" do
    it "recognizes every deploy action Model Garden exposes" do
      catalog.deployable(%({"supportedActions": {"deploy": {}}})).should be_true
      catalog.deployable(%({"supportedActions": {"multiDeployVertex": {}}})).should be_true
      catalog.deployable(%({"supportedActions": {"deployGke": {}}})).should be_true
    end

    it "is false for a managed model" do
      catalog.deployable("{}").should be_false
    end
  end

  describe "#build_publisher_model" do
    it "prefixes MaaS models with their publisher" do
      model = catalog.publisher_model("meta", %({"name": "publishers/meta/models/llama-4-maverick-maas"})).not_nil!

      model.id.should eq("meta/llama-4-maverick-maas")
      model.family.should eq("llama")
    end

    it "keeps directly served models on their bare name" do
      catalog.publisher_model("anthropic", %({"name": "publishers/anthropic/models/claude-haiku-4-5"})).not_nil!
        .id.should eq("claude-haiku-4-5")
    end

    it "skips deploy-it-yourself cards" do
      catalog.publisher_model("google",
        %({"name": "publishers/google/models/gemma-3", "supportedActions": {"deploy": {}}})).should be_nil
    end

    it "skips managed models this publisher does not serve by name" do
      catalog.publisher_model("meta", %({"name": "publishers/meta/models/llama-guard"})).should be_nil
    end
  end

  describe "#extract_capabilities" do
    it "drops function calling for OCR and embedding models" do
      catalog.capabilities_of("text-embedding-005").should eq(%w[streaming])
      catalog.capabilities_of("gemini-2.5-flash").should eq(%w[streaming function_calling])
    end
  end

  describe "#catalog" do
    it "pages through the publisher catalog and drops deprecated cards" do
      pages = [
        %({"publisherModels": [{"name": "publishers/google/models/gemini-2.5-flash"},
           {"name": "publishers/google/models/gemini-1.0-pro", "launchStage": "DEPRECATED"}],
           "nextPageToken": "page-2"}),
        %({"publisherModels": [{"name": "publishers/google/models/text-embedding-005"}]}),
      ]
      handler = ->(context : HTTP::Server::Context, _request : TransportSpec::Request) do
        VertexSpec.reply(context, pages.shift)
      end
      VertexSpec.with_server(handler) do |provider, requests|
        names = catalog(provider).catalog_of("google").map { |data| data["name"].as_s }

        names.should eq(%w[publishers/google/models/gemini-2.5-flash publishers/google/models/text-embedding-005])
        requests.first.resource.should_not contain("pageToken")
        requests.last.resource.should contain("pageToken=page-2")
      end
    end

    it "propagates a failed catalog request instead of reporting an empty catalog" do
      VertexSpec.with_server(catalog_server({"google" => failure("nope", 401)})) do |provider, _|
        expect_raises(CrystalLLM::UnauthorizedError) { catalog(provider).catalog_of("google") }
      end
    end
  end

  describe "KNOWN_GOOGLE_MODELS" do
    it "ships no id that Vertex AI serves in no region" do
      dead = %w[gemini-2.0-flash gemini-2.0-flash-exp gemini-1.5-flash gemini-1.5-flash-002
        gemini-1.5-flash-8b gemini-exp-1206 gemini-exp-1121]

      (CrystalLLM::Providers::VertexAI::Models::KNOWN_GOOGLE_MODELS & dead).should be_empty
    end
  end

  describe "#list_models" do
    it "includes the known Google models even when no publisher answers" do
      models = list_models({} of String => {Int32, String})

      models.map(&.id).should contain("gemini-2.5-flash")
      models.map(&.id).should contain("text-embedding-005")
      models.all? { |model| model.provider == "vertexai" }.should be_true
      models.first.metadata.should eq({"source" => JSON::Any.new("known_models")})
    end

    it "raises when every publisher catalog fails rather than passing off the known models as a catalog" do
      answers = CrystalLLM::Providers::VertexAI::Models::PUBLISHERS.to_h { |publisher| {publisher, failure("expired token", 401)} }

      expect_raises(CrystalLLM::Error, /google .*expired token/) { list_models(answers) }
    end

    it "raises when a single publisher fails, naming every failure" do
      expect_raises(CrystalLLM::Error, /anthropic .*boom.*qwen .*bang/m) do
        list_models({"anthropic" => failure("boom"), "qwen" => failure("bang")})
      end
    end

    it "lets the live catalog entry win over the known fallback for the same id" do
      models = list_models({"google" => models_of("gemini-2.5-flash")})
      flash = models.select { |model| model.id == "gemini-2.5-flash" }

      flash.size.should eq(1)
      flash.first.metadata["version_id"].should eq("001")
      models.map(&.id).should eq(models.map(&.id).uniq)
    end

    it "keeps embeddings out of function calling in the known fallback too" do
      embedding = list_models({} of String => {Int32, String}).find! { |model| model.id == "text-embedding-005" }

      embedding.capabilities.should eq(%w[streaming])
    end
  end

  describe "#catalog_connections" do
    it "covers the configured location and the supplementary ones" do
      provider = bare_provider("us-east5")
      connections = catalog(provider).connections

      connections.keys.should eq(%w[us-east5 global us-central1])
      connections["us-east5"].should be(provider.connection)
      connections["global"].connection.url_prefix.not_nil!.host.should eq("aiplatform.googleapis.com")
      connections["us-central1"].connection.url_prefix.not_nil!.host.should eq("us-central1-aiplatform.googleapis.com")
    end

    it "lists the configured location once when it is already a candidate" do
      catalog(bare_provider("us-central1")).connections.keys.should eq(%w[us-central1 global])
    end

    it "collapses the candidates a custom api base points at the same host" do
      catalog(bare_provider("us-east5", "https://vertex.example.com/v1beta1")).connections.keys.should eq(%w[us-east5])
    end
  end

  describe "#list_models across locations" do
    it "unions the catalogs so a model only one location serves survives" do
      models = list_across_locations({"global/google"      => models_of("gemini-2.0-flash-001"),
                                      "us-central1/google" => models_of("gemini-embedding-001")})

      catalogued = models.reject { |model| model.metadata.has_key?("source") }.map(&.id)
      catalogued.sort.should eq(%w[gemini-2.0-flash-001 gemini-embedding-001])
    end

    it "keeps one entry per id, from the configured location" do
      models = list_across_locations({"global/google"      => models_of("gemini-2.5-flash", version: "global-version"),
                                      "us-central1/google" => models_of("gemini-2.5-flash", version: "central-version")})
      flash = models.select { |model| model.id == "gemini-2.5-flash" }

      flash.size.should eq(1)
      flash.first.metadata["version_id"].should eq("global-version")
    end

    it "warns and keeps going when a supplementary location fails" do
      models = [] of CrystalLLM::Model
      log = capture_log do
        models = list_across_locations({"global/google"         => models_of("gemini-2.5-flash"),
                                        "us-central1/anthropic" => failure("boom")})
      end

      models.map(&.id).should contain("gemini-2.5-flash")
      log.should match(/us-central1.*anthropic .*boom/)
    end

    it "adds the Cloud Text-to-Speech voice models" do
      chirp = list_across_locations({} of String => {Int32, String}).find! { |model| model.id == "Chirp3-HD" }

      chirp.provider.should eq("vertexai")
      chirp.type.should eq("audio")
      chirp.name.should eq("Chirp 3: HD")
      chirp.pricing.to_h.should be_empty
    end

    it "raises when a publisher fails at the configured location" do
      expect_raises(CrystalLLM::Error, /Could not fetch the Vertex AI catalog for anthropic .*boom/) do
        list_across_locations({"global/anthropic" => failure("boom")})
      end
    end
  end
end
