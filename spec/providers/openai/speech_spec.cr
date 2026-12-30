# ported from the OpenAI examples of spec/ruby_llm/speech_custom_voices_spec.rb @ ruby_llm 2.3.0
require "../../spec_helper"
require "../../support/openai_provider"

private def speak(voice : String? = nil, *, protocol : String? = nil,
                  provider_options : String = "{}") : {CrystalLLM::Speech, JSON::Any}
  result = nil
  OpenAISpec.with_base([FakeLLM::Reply.new(body: "audio", content_type: "audio/mpeg")]) do |base, requests|
    config = OpenAISpec.config("#{base}/v1")
    config.openai_protocol = protocol
    speech = OpenAISpec.provider(config).speak("Hello", model: OpenAISpec.model("gpt-4o-mini-tts"), voice: voice,
      format: nil, provider_options: JSON.parse(provider_options).as_h)
    requests.first.resource.should eq("/v1/audio/speech")
    result = {speech, JSON.parse(requests.first.body)["voice"]}
  end
  result.not_nil!
end

describe CrystalLLM::Providers::OpenAI::Speech do
  it "sends an OpenAI custom voice id as a voice object" do
    speech, sent = speak("voice_1234")

    sent.should eq(JSON.parse(%({"id": "voice_1234"})))
    speech.voice.should eq("voice_1234")
  end

  it "sends an OpenAI custom voice as a voice object through Chat Completions too" do
    speak("voice_1234", protocol: "chat_completions").last.should eq(JSON.parse(%({"id": "voice_1234"})))
  end

  it "lets an OpenAI voice in provider options win over a custom voice id" do
    speech, sent = speak("voice_1234", provider_options: %({"voice": {"id": "voice_override"}}))

    sent.should eq(JSON.parse(%({"id": "voice_override"})))
    speech.voice.should eq("voice_override")
  end

  it "reports an OpenAI voice given in provider options" do
    speech, sent = speak(provider_options: %({"voice": "nova"}))

    sent.should eq("nova")
    speech.voice.should eq("nova")
  end

  it "keeps OpenAI built-in voices as names" do
    speak("nova").last.should eq("nova")
  end

  it "rejects a voice sample, which OpenAI cannot carry" do
    expect_raises(ArgumentError, "OpenAI speak does not accept voice_sample") do
      OpenAISpec.provider.speak("Hello", model: OpenAISpec.model("gpt-4o-mini-tts"), voice: nil, format: nil,
        voice_sample: "https://example.com/me.wav")
    end
  end
end
