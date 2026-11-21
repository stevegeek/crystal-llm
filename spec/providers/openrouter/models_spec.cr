# ported from spec/ruby_llm/providers/openrouter/models_spec.rb @ ruby_llm 2.2.3.

require "../../spec_helper"
require "../../support/openrouter_provider"

private def parser : OpenRouterSpec::Protocol
  OpenRouterSpec.protocol
end

private def parse(*models : String) : Array(CrystalLLM::Model)
  parser.parse_list_models_response(OpenAISpec.response(JSON.parse(%({"data": [#{models.join(", ")}]}))), "openrouter")
end

private def capabilities(parameters : String) : Array(String)
  parser.capabilities_for(JSON.parse(parameters))
end

describe CrystalLLM::Providers::OpenRouter::Models do
  describe "#models_url" do
    it "points at the OpenRouter catalog endpoint" do
      parser.models_url.should eq("models")
    end
  end

  describe "#list_models" do
    it "merges the catalogs, keeping the first entry of a model" do
      catalog = FakeLLM.json(%({"data": [{"id": "vendor/chat", "name": "Chat"}]}))
      embeddings = FakeLLM.json(%({"data": [{"id": "vendor/embed"}, {"id": "vendor/chat", "name": "Again"}]}))
      empty = FakeLLM.json(%({"data": []}))

      OpenRouterSpec.with_server(catalog, embeddings, empty) do |provider, requests|
        models = provider.list_models

        models.map(&.id).should eq(["vendor/chat", "vendor/embed"])
        models.first.name.should eq("Chat")
        requests.map(&.resource).should eq(%w[
          /api/v1/models /api/v1/embeddings/models /api/v1/models?output_modalities=speech
          /api/v1/models?output_modalities=transcription /api/v1/models?output_modalities=rerank
          /api/v1/models?output_modalities=decisions /api/v1/images/models
        ])
      end
    end
  end

  describe "#parse_list_models_response" do
    it "returns an empty list when the payload has no data" do
      parser.parse_list_models_response(OpenAISpec.response(JSON.parse("{}")), "openrouter").should be_empty
    end

    it "maps the OpenRouter payload onto a Model" do
      model = parse(%({"id": "anthropic/claude-haiku-4-5", "name": "Anthropic: Claude Haiku 4.5",
        "description": "Fast Claude", "created": 1700000000, "context_length": 200000,
        "architecture": {"input_modalities": ["text", "image"], "output_modalities": ["text"]},
        "top_provider": {"max_completion_tokens": 8192}, "per_request_limits": {"prompt_tokens": "100"},
        "supported_parameters": ["tools", "response_format"],
        "pricing": {"prompt": "0.000001", "completion": "0.000005", "input_cache_read": "0.0000001"}})).first

      model.id.should eq("anthropic/claude-haiku-4-5")
      model.name.should eq("Anthropic: Claude Haiku 4.5")
      model.provider.should eq("openrouter")
      model.family.should eq("anthropic")
      model.created_at.should eq(Time.unix(1_700_000_000))
      model.context_window.should eq(200_000)
      model.max_output_tokens.should eq(8192)
      model.modalities.input.should eq(%w[text image])
      model.modalities.output.should eq(["text"])
      model.capabilities.should eq(%w[streaming function_calling structured_output vision])
      model.metadata["description"].should eq("Fast Claude")
      model.metadata["per_request_limits"].should eq(JSON.parse(%({"prompt_tokens": "100"})))
      model.metadata["supported_parameters"].should eq(JSON.parse(%(["tools", "response_format"])))
    end

    it "converts per-token prices to per-million and drops the zeroed ones" do
      model = parse(%({"id": "vendor/model", "pricing": {"prompt": "0.000001", "completion": "0.000005",
        "input_cache_read": "0", "internal_reasoning": "0.00001"}})).first

      standard = model.pricing.to_h["text_tokens"]["standard"].as_h
      standard.keys.should eq(%w[input_per_million output_per_million reasoning_output_per_million])
      standard["input_per_million"].as_f.should be_close(1.0, 1e-9)
      standard["output_per_million"].as_f.should be_close(5.0, 1e-9)
      standard["reasoning_output_per_million"].as_f.should be_close(10.0, 1e-9)
    end

    it "keeps the cache write price so cached prompts are costed" do
      model = parse(%({"id": "anthropic/claude-opus-5:batch", "pricing": {"prompt": "0.0000025",
        "completion": "0.0000125", "input_cache_read": "0.00000025", "input_cache_write": "0.000003125"}})).first

      model.price(:cache_write).not_nil!.should be_close(3.125, 1e-9)
      model.price(:cache_read).not_nil!.should be_close(0.25, 1e-9)
    end

    it "keeps the lifecycle dates OpenRouter reports" do
      model = parse(%({"id": "z-ai/glm-4.5", "knowledge_cutoff": "2024-12-31",
        "expiration_date": "2026-12-31"})).first

      model.knowledge_cutoff.should eq(Time.utc(2024, 12, 31))
      model.metadata["expiration_date"].should eq("2026-12-31")
    end

    it "leaves created_at nil when OpenRouter omits the timestamp" do
      model = parse(%({"id": "vendor/model"})).first

      model.created_at.should be_nil
      model.capabilities.should be_empty
      model.knowledge_cutoff.should be_nil
    end

    it "derives vision and video capabilities from the input modalities" do
      gemini, mercury = parse(
        %({"id": "google/gemini-3.5-flash-lite", "architecture": {
          "input_modalities": ["text", "image", "video", "file", "audio"], "output_modalities": ["text"]}}),
        %({"id": "inception/mercury-3", "architecture": {"input_modalities": ["text"],
          "output_modalities": ["text"]}}))

      gemini.supports?(:vision).should be_true
      gemini.supports?(:video).should be_true
      mercury.supports?(:vision).should be_false
    end

    it "preserves the rerank output modality" do
      model = parse(%({"id": "voyageai/rerank-2.5-lite", "architecture": {"input_modalities": ["text"],
        "output_modalities": ["rerank"]}})).first

      model.modalities.to_h.should eq(OpenRouterSpec.json(%({"input": ["text"], "output": ["rerank"]})))
      model.type.should eq("rerank")
    end

    it "reads decision models as judgment models" do
      model = parse(%({"id": "typesafe/jev-1.14", "supported_parameters": [], "architecture": {
        "input_modalities": ["text", "image"], "output_modalities": ["decisions"]}})).first

      model.modalities.to_h.should eq(OpenRouterSpec.json(%({"input": ["text", "image"], "output": ["judgment"]})))
      model.type.should eq("judgment")
      model.supports?(:judgment).should be_true
      model.supports?(:streaming).should be_false
    end

    it "names the speech, transcription, and image capabilities of the other catalogs" do
      speech, transcription, image = parse(
        %({"id": "vendor/tts", "architecture": {"input_modalities": ["text"], "output_modalities": ["speech"]}}),
        %({"id": "vendor/stt", "architecture": {"input_modalities": ["audio"],
          "output_modalities": ["transcription"]}}),
        %({"id": "vendor/image", "architecture": {"input_modalities": ["text"], "output_modalities": ["image"]}}))

      speech.modalities.output.should eq(["audio"])
      speech.capabilities.should eq(["speech_generation"])
      transcription.modalities.output.should eq(["text"])
      transcription.capabilities.should eq(["transcription"])
      image.capabilities.should eq(["image_generation"])
    end
  end

  describe "#supported_parameters_to_capabilities" do
    it "returns nothing when the model lists no parameters" do
      parser.capabilities_for(nil).should be_empty
      capabilities("null").should be_empty
    end

    it "always claims streaming" do
      capabilities("[]").should eq(["streaming"])
    end

    it "maps tools and tool_choice to function calling" do
      capabilities(%(["tools"])).should contain("function_calling")
      capabilities(%(["tool_choice"])).should contain("function_calling")
    end

    it "preserves explicit tool selection and parallel call controls" do
      found = capabilities(%(["tools", "tool_choice", "parallel_tool_calls"]))

      found.should contain("function_calling")
      found.should contain("tool_choice")
      found.should contain("parallel_tool_calls")
    end

    it "does not infer parallel controls from tool selection" do
      found = capabilities(%(["tools", "tool_choice"]))

      found.should contain("tool_choice")
      found.should_not contain("parallel_tool_calls")
    end

    it "recognizes explicit JSON schema support without a response format flag" do
      capabilities(%(["structured_outputs"])).should contain("structured_output")
    end

    it "accepts the parameter definitions returned by the image catalog" do
      capabilities(%({"aspect_ratio": {"type": "enum", "values": ["1:1", "auto"]},
        "n": {"type": "range", "min": 1, "max": 1}})).should eq(["streaming"])
    end

    it "maps the remaining parameters onto capabilities" do
      capabilities(%(["response_format", "batch", "logit_bias", "top_k"])).sort.should eq(
        %w[batch streaming structured_output])
    end
  end
end
