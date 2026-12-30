# ported from spec/ruby_llm/protocols/deepgram/models_spec.rb @ ruby_llm 2.3.0.

require "../deepgram_helper"

# Shaped after the models list response at
# https://developers.deepgram.com/reference/manage/models/list
private BODY = <<-JSON
  {"stt": [{"name": "nova-3", "canonical_name": "nova-3", "architecture": "base", "languages": ["en", "en-us"],
            "version": "2021-11-10.1", "uuid": "6b28e919-8427-4f32-9847-492e2efd7daf", "batch": true,
            "streaming": true, "formatted_output": true}],
   "tts": [{"name": "zeus", "canonical_name": "aura-2-zeus-en", "architecture": "aura-2",
            "languages": ["en", "en-US"], "version": "2025-04-07.0",
            "uuid": "2baf189d-91ac-481d-b6d1-750888667b31",
            "metadata": {"accent": "American", "age": "Adult",
                         "tags": ["masculine", "deep", "trustworthy", "smooth"], "use_cases": ["IVR"]}}]}
  JSON

private def parse(body : String = BODY) : Array(CrystalLLM::Model)
  DeepgramSpec.protocol.parse_list_models_response(AudioSpec.response(JSON.parse(body)), "deepgram")
end

describe CrystalLLM::Protocols::Deepgram::Models do
  describe "#models_url" do
    it "lists the models Deepgram serves" do
      DeepgramSpec.protocol.models_url.should eq("v1/models")
    end
  end

  describe "#parse_list_models_response" do
    it "reads both the stt and tts groups" do
      parse.map(&.id).should eq(["nova-3", "aura-2-zeus-en"])
    end

    it "describes the listening models" do
      model = parse.first

      model.name.should eq("nova-3")
      model.provider.should eq("deepgram")
      model.family.should eq("base")
      model.modalities.input.should eq(%w[audio])
      model.modalities.output.should eq(%w[text])
      model.capabilities.should eq(%w[transcription])
      model.metadata["architecture"].should eq("base")
      model.metadata["languages"].should eq(JSON.parse(%(["en", "en-us"])))
      model.metadata["version"].should eq("2021-11-10.1")
      model.metadata.has_key?("voice").should be_false
    end

    it "takes the callable canonical name as the id and keeps the voice name" do
      model = parse.last

      model.id.should eq("aura-2-zeus-en")
      model.name.should eq("aura-2-zeus-en")
      model.family.should eq("aura-2")
      model.modalities.input.should eq(%w[text])
      model.modalities.output.should eq(%w[audio])
      model.capabilities.should be_empty
      model.metadata["voice"].should eq("zeus")
      model.metadata["accent"].should eq("American")
      model.metadata["use_cases"].should eq(JSON.parse(%(["IVR"])))
    end

    it "collapses the rows of a model listed once per language, without what they disagree on" do
      models = parse(%({"stt": [
        {"name": "nova-3", "canonical_name": "nova-3-general", "architecture": "nova-3", "languages": ["es"],
         "version": "2025-01-01.0"},
        {"name": "nova-3", "canonical_name": "nova-3-general", "architecture": "nova-3", "languages": ["en", "es"],
         "version": "2025-02-02.0"},
        {"name": "flux-general-en", "languages": ["en"]}]}))

      models.map(&.id).should eq(%w[nova-3-general flux-general-en])
      models.first.metadata["languages"].should eq(JSON.parse(%(["en", "es"])))
      models.first.metadata["architecture"].should eq("nova-3")
      models.first.metadata.has_key?("version").should be_false
      models.first.metadata["voice"].should eq("nova-3")
      models.last.capabilities.should be_empty
      models.last.family.should be_nil
    end

    it "survives a response with neither group" do
      parse("{}").should be_empty
    end
  end

  it "lists the models of the provider" do
    AudioSpec.with_base(FakeLLM.json(BODY)) do |base, requests|
      models = DeepgramSpec.provider(DeepgramSpec.config(base)).list_models

      requests.first.resource.should eq("/v1/models")
      requests.first.headers["Authorization"].should eq("Token deepgram-key")
      models.map(&.id).should eq(["nova-3", "aura-2-zeus-en"])
    end
  end
end
