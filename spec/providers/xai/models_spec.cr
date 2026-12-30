# ported from spec/ruby_llm/providers/xai/models_spec.rb @ ruby_llm 2.3.0.

require "../../spec_helper"
require "../../support/xai_provider"

private def models(body : String) : Array(CrystalLLM::Model)
  XAISpec.chat_completions.parse_list_models_response(OpenAISpec.response(JSON.parse(body)), "xai")
end

describe CrystalLLM::Providers::XAI::Models do
  describe "#parse_list_models_response" do
    it "keeps only metadata the model list reports" do
      listed = models(%({"data": [
        {"id": "grok-4.3", "object": "model", "created": 1777068000, "owned_by": "xai"},
        {"id": "grok-4.20-0309-non-reasoning", "object": "model", "created": 1777068000, "owned_by": "xai"}]}))
      reasoning_model = listed.find! { |model| model.id == "grok-4.3" }
      non_reasoning_model = listed.find! { |model| model.id == "grok-4.20-0309-non-reasoning" }

      reasoning_model.name.should eq("grok-4.3")
      reasoning_model.provider.should eq("xai")
      reasoning_model.created_at.should eq(Time.unix(1777068000))
      reasoning_model.metadata.should eq(XAISpec.json(%({"object": "model", "owned_by": "xai"})))
      reasoning_model.capabilities.should be_empty
      reasoning_model.modalities.input.should be_empty
      reasoning_model.modalities.output.should be_empty

      non_reasoning_model.capabilities.should be_empty

      speech = listed.find! { |model| model.id == "grok-tts" }
      speech.family.should eq("grok")
    end

    it "does not guess modalities from model ids" do
      listed = models(%({"data": [{"id": "grok-imagine-image", "object": "model", "owned_by": "xai"},
                                  {"id": "grok-imagine-video", "object": "model", "owned_by": "xai"}]}))
      image_model = listed.find! { |model| model.id == "grok-imagine-image" }
      video_model = listed.find! { |model| model.id == "grok-imagine-video" }

      image_model.modalities.input.should be_empty
      image_model.modalities.output.should be_empty
      image_model.capabilities.should be_empty
      image_model.created_at.should be_nil
      video_model.modalities.input.should be_empty
      video_model.modalities.output.should be_empty
      video_model.capabilities.should be_empty
    end

    it "appends the speech and transcription services the list leaves out" do
      listed = models(%({"data": []}))

      listed.map(&.id).should eq(%w[grok-tts grok-stt])
      listed.map(&.name).should eq(["Grok TTS", "Grok STT"])
      listed[0].modalities.input.should eq(%w[text])
      listed[0].modalities.output.should eq(%w[audio])
      listed[0].capabilities.should be_empty
      listed[1].modalities.input.should eq(%w[audio])
      listed[1].modalities.output.should eq(%w[text])
      listed[1].capabilities.should eq(%w[transcription])
    end

    it "lists models through the provider" do
      XAISpec.with_server(FakeLLM.json(%({"data": [{"id": "grok-4.3", "object": "model"}]}))) do |provider, requests|
        provider.list_models.map(&.id).should eq(%w[grok-4.3 grok-tts grok-stt])
        requests.first.resource.should eq("/v1/models")
      end
    end
  end
end
