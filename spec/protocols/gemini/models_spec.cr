# ported from spec/ruby_llm/protocols/gemini/models_spec.rb @ ruby_llm 2.2.3.

require "../../spec_helper"
require "../../support/gemini_provider"

private def json(text : String) : JSON::Any
  JSON.parse(text)
end

private def parse(body : String) : Array(CrystalLLM::Model)
  GeminiSpec.protocol(nil).parse_list_models_response(GeminiSpec.response(json(body)), "gemini")
end

private FLASH = %({"models": [{
  "name": "models/gemini-2.0-flash-001",
  "displayName": "Gemini 2.0 Flash",
  "version": "001",
  "description": "Fast Gemini model",
  "supportedGenerationMethods": ["generateContent"]
}]})

describe CrystalLLM::Protocols::Gemini::Models do
  describe "#parse_list_models_response" do
    it "keeps only metadata the provider reports" do
      model = parse(FLASH).first

      model.id.should eq("gemini-2.0-flash-001")
      model.name.should eq("Gemini 2.0 Flash")
      model.provider.should eq("gemini")
      model.family.should be_nil
      model.context_window.should be_nil
      model.max_output_tokens.should be_nil
      model.capabilities.should be_empty
      model.pricing.to_h.should be_empty
      model.metadata.should eq(json(%({
        "version": "001",
        "description": "Fast Gemini model",
        "supported_generation_methods": ["generateContent"]
      })).as_h)
    end

    it "maps the operations reported by the provider" do
      model = parse(%({"models": [{"name": "models/gemini-embedding-test", "supportedGenerationMethods":
        ["embedContent", "asyncBatchEmbedContent", "createCachedContent", "bidiGenerateContent"]}]})).first

      model.type.should eq("embedding")
      model.modalities.to_h.should eq(json(%({"input": ["text"], "output": ["embeddings"]})).as_h)
      model.capabilities.sort.should eq(%w[batch caching realtime streaming])
    end

    # Carried over from the 1.16 specs: the limits the listing reports.
    it "reads the context window and the output limit" do
      model = parse(%({"models": [{"name": "models/gemini-2.0-flash", "displayName": "Gemini 2.0 Flash",
        "inputTokenLimit": 1048576, "outputTokenLimit": 8192, "version": "2.0",
        "supportedGenerationMethods": ["generateContent"]}]})).first

      model.id.should eq("gemini-2.0-flash")
      model.context_window.should eq(1_048_576)
      model.max_output_tokens.should eq(8_192)
    end

    # Additions.
    it "names a model after its id when it has no display name, and reports batches of chat requests" do
      model = parse(%({"models": [{"name": "models/gemini-test",
        "supportedGenerationMethods": ["generateContent", "batchGenerateContent"]}]})).first

      model.name.should eq("gemini-test")
      model.capabilities.should eq(["batch"])
      model.metadata["version"].raw.should be_nil
      model.metadata["supported_generation_methods"].should eq(json(%(["generateContent", "batchGenerateContent"])))
    end

    it "reads a model that reports no generation methods, and a listing without models" do
      model = parse(%({"models": [{"name": "models/aqa"}]})).first

      model.id.should eq("aqa")
      model.capabilities.should be_empty
      model.metadata["supported_generation_methods"].should eq(json("[]"))
      parse("{}").should be_empty
    end
  end

  # Addition.
  describe "#models_url" do
    it "lists the models collection" do
      GeminiSpec.protocol(nil).models_url.should eq("models")
    end
  end

  # Additions: the listing through the provider and a local server.
  describe "#list_models" do
    it "asks for pages of a thousand models" do
      GeminiSpec.with_server(FakeLLM.json(FLASH)) do |provider, requests|
        models = provider.list_models

        models.map(&.id).should eq(["gemini-2.0-flash-001"])
        models.first.provider.should eq("gemini")
        requests.size.should eq(1)
        requests.first.method.should eq("GET")
        requests.first.resource.should eq("/v1beta/models?pageSize=1000")
        requests.first.headers["x-goog-api-key"].should eq("test-key")
      end
    end

    it "follows nextPageToken until the last page" do
      first = %({"models": [{"name": "models/one"}], "nextPageToken": "page two"})
      second = %({"models": [{"name": "models/two"}, {"name": "models/three"}], "nextPageToken": "p3"})
      third = %({"models": [{"name": "models/four"}]})

      GeminiSpec.with_server(FakeLLM.json(first), FakeLLM.json(second), FakeLLM.json(third)) do |provider, requests|
        provider.list_models.map(&.id).should eq(%w[one two three four])

        queries = requests.map { |request| URI.parse(request.resource).query_params.to_h }
        requests.map { |request| URI.parse(request.resource).path }.uniq!.should eq(["/v1beta/models"])
        queries.should eq([
          {"pageSize" => "1000"},
          {"pageSize" => "1000", "pageToken" => "page two"},
          {"pageSize" => "1000", "pageToken" => "p3"},
        ])
      end
    end

    it "returns no models for an empty listing" do
      GeminiSpec.with_server(FakeLLM.json("{}")) do |provider, requests|
        provider.list_models.should be_empty
        requests.size.should eq(1)
      end
    end
  end
end
