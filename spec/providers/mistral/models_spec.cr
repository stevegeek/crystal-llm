# ported from spec/ruby_llm/providers/mistral/models_spec.rb @ ruby_llm 2.3.0.

require "../../spec_helper"
require "../../support/mistral_provider"

private def model_data : Hash(String, JSON::Any)
  JSON.parse(<<-JSON).as_h
    {
      "id": "mistral-test",
      "object": "model",
      "owned_by": "mistralai",
      "description": "A test model",
      "max_context_length": 262144,
      "aliases": ["mistral-test-latest"],
      "deprecation": "2026-08-31T12:00:00Z",
      "deprecation_replacement_model": "mistral-medium-3-5",
      "capabilities": {
        "completion_chat": true,
        "function_calling": true,
        "vision": false,
        "audio_speech": true
      }
    }
    JSON
end

private def parse(data : Hash(String, JSON::Any)) : CrystalLLM::Model
  response = MistralSpec.response({"data" => [data]})
  MistralSpec.chat_completions.parse_list_models_response(response, "mistral").first
end

describe CrystalLLM::Providers::Mistral::Models do
  describe "#parse_list_models_response" do
    it "keeps the model identity from the provider" do
      model = parse(model_data)

      model.id.should eq("mistral-test")
      model.name.should eq("mistral-test")
      model.provider.should eq("mistral")
      model.created_at.should be_nil
    end

    it "takes the context window the listing reports" do
      model = parse(model_data)

      model.context_window.should eq(262_144)
      model.max_output_tokens.should be_nil
    end

    it "adds only capabilities the listing reports" do
      parse(model_data).capabilities.sort.should eq(%w[function_calling speech_generation])
    end

    it "gives image input to the models the listing marks as vision" do
      data = model_data
      data["capabilities"].as_h["vision"] = JSON::Any.new(true)
      model = parse(data)

      model.modalities.input.should eq(%w[text image])
      model.modalities.output.should eq(%w[text audio])
      model.capabilities.should contain("vision")
    end

    it "gives image input to the models the listing marks as OCR" do
      data = model_data
      data["capabilities"] = JSON.parse(%({"ocr": true}))
      model = parse(data)

      model.modalities.input.should eq(%w[text image])
      model.capabilities.should eq(%w[vision])
    end

    it "reads a transcription model's audio input" do
      data = model_data
      data["capabilities"] = JSON.parse(%({"audio_transcription": true, "audio_transcription_realtime": true}))
      model = parse(data)

      model.modalities.input.should eq(%w[audio])
      model.modalities.output.should eq(%w[text])
      model.capabilities.should eq(%w[transcription realtime])
    end

    it "recognizes an embedding operation from the provider description" do
      data = model_data
      data["id"] = JSON::Any.new("codestral-embed")
      data["description"] = JSON::Any.new("Official Codestral embedding model")
      data["capabilities"] = JSON.parse(%({"completion_chat": false}))
      model = parse(data)

      model.modalities.input.should eq(%w[text])
      model.modalities.output.should eq(%w[embeddings])
      model.type.should eq("embedding")
    end

    it "keeps the deprecation, description and aliases in metadata" do
      metadata = parse(model_data).metadata

      metadata["object"].should eq("model")
      metadata["owned_by"].should eq("mistralai")
      metadata["description"].should eq("A test model")
      metadata["aliases"].should eq(JSON.parse(%(["mistral-test-latest"])))
      metadata["deprecation"].should eq("2026-08-31T12:00:00Z")
      metadata["deprecation_replacement_model"].should eq("mistral-medium-3-5")
    end

    it "does not invent metadata the listing omits" do
      data = model_data
      data.delete("max_context_length")
      data.delete("capabilities")
      data.delete("deprecation")
      data["aliases"] = JSON::Any.new([] of JSON::Any)
      model = parse(data)

      model.context_window.should be_nil
      model.capabilities.should be_empty
      model.pricing.to_h.should be_empty
      model.metadata.has_key?("deprecation").should be_false
      model.metadata.has_key?("aliases").should be_false
    end
  end

  describe "#list_models" do
    it "lists the models of the provider's own endpoint" do
      MistralSpec.with_server(FakeLLM.json({data: [model_data]})) do |provider, requests|
        provider.list_models.map(&.id).should eq(%w[mistral-test])
        requests.first.method.should eq("GET")
        requests.first.resource.should eq("/v1/models")
      end
    end
  end

  describe ".models_dev_alias" do
    it "takes the models.dev entry of one of the model's aliases under the listed id" do
      source = CrystalLLM::Model.build(id: "mistral-small-latest", provider: "mistral", context_window: 128_000)
      listed = parse(JSON.parse(%({"id": "mistral-small-2603", "aliases": ["mistral-tiny", "mistral-small-latest"]})).as_h)

      aliased = CrystalLLM::Providers::Mistral.models_dev_alias("mistral-small-2603",
        {"mistral:mistral-small-latest" => source}, listed).not_nil!

      aliased.id.should eq("mistral-small-2603")
      aliased.context_window.should eq(128_000)
    end

    it "has none for a model without a known alias" do
      listed = parse(model_data)

      CrystalLLM::Providers::Mistral.models_dev_alias("mistral-test", {} of String => CrystalLLM::Model, listed)
        .should be_nil
      CrystalLLM::Providers::Mistral.models_dev_alias("mistral-test", {} of String => CrystalLLM::Model).should be_nil
    end
  end
end
