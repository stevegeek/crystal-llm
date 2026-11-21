# ported from spec/ruby_llm/protocols/openrouter/transcription_spec.rb @ ruby_llm 2.2.3.
# The example recorded against the live API is not ported.

require "../../spec_helper"
require "../../support/openrouter_provider"

private MODEL = "openai/gpt-4o-transcribe-diarize"

private def audio : IO::Memory
  IO::Memory.new("wav bytes")
end

private def transcribe(provider : CrystalLLM::Providers::OpenRouter, **options) : CrystalLLM::Transcription
  provider.transcribe(CrystalLLM::Attachment.new(audio, filename: "ruby.wav"), **options,
    model: OpenRouterSpec.model(MODEL), language: nil)
end

describe CrystalLLM::Protocols::OpenRouter::Transcription do
  it "sends JSON diarization options and preserves segment and word speakers with actual cost" do
    reply = FakeLLM.json(%({"text": "Ruby.", "duration": 4, "segments": [{"text": "Ruby.", "speaker": 0}],
      "words": [{"word": "Ruby.", "speaker": 0}], "usage": {"seconds": 4, "cost": 0.0001}}))

    OpenRouterSpec.with_server(reply) do |provider, requests|
      result = transcribe(provider, speaker_names: [] of String,
        provider_options: OpenRouterSpec.json(%({"provider": {"options": {"azure": {"custom": "value"}}}})))

      result.text.should eq("Ruby.")
      result.segments.not_nil![0]["speaker"].should eq(0)
      result.words.not_nil![0]["speaker"].should eq(0)
      result.cost.total.should eq(0.0001)
      requests.size.should eq(1)
      requests.first.resource.should eq("/api/v1/audio/transcriptions")
      requests.first.headers["Content-Type"].should start_with("application/json")
      payload = JSON.parse(requests.first.body)
      payload["model"].should eq(MODEL)
      payload.dig("input_audio", "data").should eq(Base64.strict_encode("wav bytes"))
      payload.dig("input_audio", "format").should eq("wav")
      payload["response_format"].should eq("verbose_json")
      payload.dig("provider", "options", "azure", "diarization").should eq(JSON.parse(%({"enabled": true})))
      payload.dig("provider", "options", "deepgram").should eq(JSON.parse(%({"diarize": true})))
      payload.dig("provider", "options", "azure", "custom").should eq("value")
    end
  end

  it "asks for plain JSON without diarization, with the language and temperature given" do
    OpenRouterSpec.with_server(FakeLLM.json(%({"text": "Ruby."}))) do |provider, requests|
      provider.transcribe(audio, model: OpenRouterSpec.model(MODEL), language: "en", temperature: 0.2)
        .text.should eq("Ruby.")

      payload = JSON.parse(requests.first.body)
      payload["response_format"].should eq("json")
      payload["language"].should eq("en")
      payload["temperature"].should eq(0.2)
      payload.as_h.has_key?("provider").should be_false
    end
  end

  it "rejects unsupported speaker identity, prompt and output options before sending audio" do
    OpenRouterSpec.with_server(FakeLLM.json(%({"text": "Ruby."}))) do |provider, requests|
      expect_raises(ArgumentError, /speaker identities/) { transcribe(provider, speaker_names: ["Alice"]) }
      expect_raises(ArgumentError, /speaker identities/) { transcribe(provider, speaker_references: [audio]) }
      expect_raises(ArgumentError, /ignores prompt/) { transcribe(provider, prompt: "Ruby") }
      expect_raises(ArgumentError, /json or verbose_json/) { transcribe(provider, format: "srt") }
      expect_raises(ArgumentError, /diarization requires verbose_json/) do
        transcribe(provider, speaker_names: [] of String, format: "json")
      end
      requests.should be_empty
    end
  end

  it "does not stream" do
    OpenRouterSpec.with_server(FakeLLM.json(%({"text": "Ruby."}))) do |provider, requests|
      expect_raises(CrystalLLM::Error, /doesn't support streaming transcription/) do
        provider.transcribe(audio, model: OpenRouterSpec.model(MODEL), language: nil) { }
      end
      requests.should be_empty
    end
  end
end
