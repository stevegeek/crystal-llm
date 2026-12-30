# ported from spec/ruby_llm/protocols/elevenlabs/models_spec.rb @ ruby_llm 2.3.0.

require "../elevenlabs_helper"

# The models the list endpoint leaves out.
private UNLISTED = %w[
  scribe_v2 scribe_v2_realtime music_v1 music_v2 music_v2_5 eleven_text_to_sound_v2 eleven_text_to_sound_v3
]

private def parse(body : String) : Array(CrystalLLM::Model)
  ElevenLabsSpec.protocol.parse_list_models_response(AudioSpec.response(JSON.parse(body)), "elevenlabs")
end

describe CrystalLLM::Protocols::ElevenLabs::Models do
  describe "#models_url" do
    it "lists models rather than voices" do
      ElevenLabsSpec.protocol.models_url.should eq("v1/models")
    end
  end

  describe "#parse_list_models_response" do
    it "reads the bare array ElevenLabs returns" do
      models = parse(<<-JSON)
        [{"model_id": "eleven_v3", "name": "Eleven v3", "can_do_text_to_speech": true,
          "description": "Our most emotionally rich model."},
         {"model_id": "eleven_multilingual_sts_v2", "name": "Eleven Multilingual v2 (STS)",
          "can_do_voice_conversion": true}]
        JSON
      speech = models.find!(&.id.==("eleven_v3"))
      conversion = models.find!(&.id.==("eleven_multilingual_sts_v2"))

      speech.name.should eq("Eleven v3")
      speech.provider.should eq("elevenlabs")
      speech.family.should eq("eleven")
      speech.modalities.input.should eq(%w[text])
      speech.modalities.output.should eq(%w[audio])
      speech.capabilities.should eq(%w[speech_generation])
      speech.metadata.should eq(AudioSpec.options(%({"description": "Our most emotionally rich model."})))
      conversion.modalities.input.should eq(%w[audio])
      conversion.modalities.output.should eq(%w[audio])
    end

    it "appends the Scribe models the list endpoint leaves out" do
      scribe = parse(%([{"model_id": "eleven_v3", "name": "Eleven v3"}])).find!(&.id.==("scribe_v2"))

      scribe.name.should eq("Scribe v2")
      scribe.family.should eq("scribe")
      scribe.capabilities.should eq(%w[transcription])
      scribe.modalities.input.should eq(%w[audio])
      scribe.modalities.output.should eq(%w[text])
    end

    it "keeps the listed entry when the endpoint does return a Scribe model" do
      models = parse(%([{"model_id": "scribe_v2", "name": "Scribe v2 (listed)"}]))

      models.map(&.id).first(2).should eq(%w[scribe_v2 scribe_v2_realtime])
      models.count(&.id.==("scribe_v2")).should eq(1)
      models.first.name.should eq("Scribe v2 (listed)")
      models.first.capabilities.should eq(%w[transcription])
    end

    it "appends the music and sound effect models the list endpoint leaves out" do
      models = parse(%([{"model_id": "eleven_v3", "name": "Eleven v3"}]))
      music = models.find!(&.id.==("music_v1"))
      sound = models.find!(&.id.==("eleven_text_to_sound_v2"))

      music.provider.should eq("elevenlabs")
      music.family.should eq("eleven_music")
      music.type.should eq("audio")
      sound.family.should eq("eleven_sound")
      sound.type.should eq("audio")
      sound.modalities.input.should eq(%w[text])
      sound.modalities.output.should eq(%w[audio])
    end

    it "falls back to a formatted name when the entry has none" do
      parse(%([{"model_id": "eleven_flash_v2_5"}])).first.name.should eq("eleven_flash_v2_5")
    end

    it "reads fine tuning, and lists only the models it appends for a body that is not a list" do
      parse(%([{"model_id": "eleven_turbo_v2", "can_be_finetuned": true}])).first.capabilities
        .should eq(%w[fine_tuning])
      parse("{}").map(&.id).should eq(UNLISTED)
    end
  end

  it "lists the models of the provider" do
    AudioSpec.with_base(FakeLLM.json(%([{"model_id": "eleven_v3", "can_do_text_to_speech": true}]))) do |base, requests|
      models = ElevenLabsSpec.provider(ElevenLabsSpec.config(base)).list_models

      requests.first.resource.should eq("/v1/models")
      requests.first.headers["xi-api-key"].should eq("elevenlabs-key")
      models.map(&.id).should eq(["eleven_v3"] + UNLISTED)
    end
  end
end
