# ported from spec/ruby_llm/providers/gpustack/models_spec.rb @ ruby_llm 2.2.3
require "../../spec_helper"
require "../../support/compatible_providers"

# The replies to the per-category queries, in the order the protocol asks.
private def categories(models : Hash(String, String)) : Array(FakeLLM::Reply)
  CrystalLLM::Providers::GPUStack::Models::CATEGORIES.map do |category|
    FakeLLM.json(%({"object": "list", "data": #{models[category]? || "[]"}}))
  end
end

private def list_models(models : Hash(String, String)) : Array(CrystalLLM::Model)
  listed = [] of CrystalLLM::Model
  OpenAISpec.with_base(categories(models)) do |base, requests|
    listed = GPUStackSpec.protocol(GPUStackSpec.provider("#{base}/v1")).list_models
    requests.map(&.resource).should eq(
      CrystalLLM::Providers::GPUStack::Models::CATEGORIES.map do |category|
        "/v1/models?with_meta=true&categories=#{category}"
      end)
  end
  listed
end

private def parse(body : String) : Array(CrystalLLM::Model)
  GPUStackSpec.protocol.parse_list_models_response(CompatSpec.response(JSON.parse(body)), "gpustack")
end

describe CrystalLLM::Providers::GPUStack::Models do
  describe "#models_url" do
    it "asks the catalog for model meta" do
      GPUStackSpec.protocol.models_url.should eq("models?with_meta=true")
    end
  end

  describe "#list_models" do
    it "queries each category and maps the OpenAI list format onto Models" do
      models = list_models({
        "llm" => %([{"id": "qwen3", "object": "model", "created": 1735770000, "owned_by": "gpustack",
                     "meta": {"n_ctx": 32768, "support_tool_calls": true, "support_reasoning": true}}]),
        "embedding" => %([{"id": "bge-m3", "object": "model", "owned_by": "gpustack"}]),
      })

      models.map(&.id).sort!.should eq(%w[bge-m3 qwen3])
      qwen = models.find! { |model| model.id == "qwen3" }
      qwen.provider.should eq("gpustack")
      qwen.family.should eq("gpustack")
      qwen.created_at.should eq(Time.unix(1_735_770_000))
      qwen.context_window.should eq(32_768)
      qwen.max_output_tokens.should eq(32_768)
      qwen.capabilities.sort.should eq(%w[function_calling json_mode reasoning streaming structured_output])
      qwen.modalities.input.should eq(["text"])
      qwen.modalities.output.should eq(["text"])
      qwen.metadata["owned_by"].should eq("gpustack")
      qwen.metadata["categories"].should eq(JSON.parse(%(["llm"])))
      qwen.metadata["meta"]["n_ctx"].should eq(32_768)
    end

    it "keeps owner-prefixed ids and reads vLLM-style meta" do
      model = list_models({
        "llm" => %([{"id": "alice/qwen3-vl", "object": "model", "owned_by": "alice",
                     "meta": {"max_model_len": 131072, "support_vision": true, "support_audio": true}}]),
      }).first

      model.id.should eq("alice/qwen3-vl")
      model.context_window.should eq(131_072)
      model.capabilities.should contain("vision")
      model.modalities.input.should eq(%w[text image audio])
    end

    it "merges models that appear under several categories" do
      voxbox = %([{"id": "voxbox", "object": "model", "owned_by": "gpustack"}])
      models = list_models({"speech_to_text" => voxbox, "text_to_speech" => voxbox})

      models.size.should eq(1)
      models.first.metadata["categories"].should eq(JSON.parse(%(["speech_to_text", "text_to_speech"])))
      models.first.modalities.input.should eq(%w[text audio])
      models.first.modalities.output.should eq(%w[text audio])
    end

    it "maps image and embedding categories onto their output modality" do
      models = list_models({
        "embedding" => %([{"id": "bge-m3", "object": "model", "owned_by": "gpustack"}]),
        "image"     => %([{"id": "flux.1", "object": "model", "owned_by": "gpustack"}]),
      })
      embedding = models.find! { |model| model.id == "bge-m3" }
      image = models.find! { |model| model.id == "flux.1" }

      embedding.capabilities.should be_empty
      embedding.modalities.output.should eq(["embeddings"])
      image.modalities.output.should eq(["image"])
    end

    it "returns an empty list when no category has models" do
      list_models({} of String => String).should be_empty
    end
  end

  describe "#parse_list_models_response" do
    it "parses a plain OpenAI list without meta or categories" do
      model = parse(%({"object": "list", "data": [{"id": "qwen3", "object": "model", "owned_by": "gpustack"}]})).first

      model.id.should eq("qwen3")
      model.created_at.should be_nil
      model.context_window.should be_nil
      model.capabilities.should be_empty
      model.pricing.to_h.should be_empty
    end

    it "returns an empty list when the payload has no data" do
      parse("{}").should be_empty
    end
  end
end
