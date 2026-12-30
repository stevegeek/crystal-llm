# ported from the OpenRouter examples of spec/ruby_llm/speech_custom_voices_spec.rb @ ruby_llm 2.3.0
require "../../spec_helper"
require "../../support/openrouter_provider"

private def input_audio(sample) : JSON::Any
  sent = nil
  OpenRouterSpec.with_server([FakeLLM::Reply.new(body: "audio", content_type: "audio/mpeg")]) do |provider, requests|
    provider.speak("Hello", model: OpenRouterSpec.model("mistralai/voxtral-mini-tts-2603"), voice: nil, format: nil,
      voice_sample: sample)
    sent = JSON.parse(requests.first.body)["input_references"]
  end
  sent.not_nil!
end

describe CrystalLLM::Providers::OpenRouter::Speech do
  it "sends an OpenRouter voice sample as an input reference" do
    sample = CrystalLLM::Attachment.new(IO::Memory.new("RIFF audio"), filename: "me.wav")

    input_audio(sample).should eq(JSON.parse([{type: "input_audio", input_audio: {
      data: "data:audio/wav;base64,#{Base64.strict_encode("RIFF audio")}",
    }}].to_json))
  end

  it "passes a voice sample URL to OpenRouter as a URL" do
    input_audio("https://example.com/me.wav")[0]["input_audio"]
      .should eq(JSON.parse(%({"url": "https://example.com/me.wav"})))
  end
end
