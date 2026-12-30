# ported from spec/ruby_llm/protocols/gemini/speech_spec.rb @ ruby_llm 2.3.0.

require "../../spec_helper"
require "../../support/gemini_provider"

private MODEL = "gemini-2.5-flash-preview-tts"

private def protocol : CrystalLLM::Protocols::Gemini
  GeminiSpec.protocol(GeminiSpec.model(MODEL))
end

private def audio_body(usage : String? = nil) : String
  data = Base64.strict_encode("pcm bytes")
  body = %({"candidates": [{"content": {"parts": [{"inlineData": {"data": "#{data}"}}]}}])
  body += %(, "usageMetadata": #{usage}) if usage
  body + "}"
end

private def response(body : String) : CrystalLLM::Transport::Response
  GeminiSpec.response(JSON.parse(body))
end

describe CrystalLLM::Protocols::Gemini::Speech do
  describe "#render_speech_payload" do
    it "renders a Gemini single-speaker speech payload" do
      payload = protocol.render_speech_payload("Hello", model: MODEL, voice: nil, format: nil,
        provider_options: GeminiSpec::Payload.new)

      payload.should eq(JSON.parse(%({
        "contents": [{"role": "user", "parts": [{"text": "Hello"}]}],
        "generationConfig": {
          "responseModalities": ["AUDIO"],
          "speechConfig": {"voiceConfig": {"prebuiltVoiceConfig": {"voiceName": "Kore"}}}
        },
        "model": "gemini-2.5-flash-preview-tts"
      })).as_h)
    end

    # Addition: the voice the caller chose, the one format, and the
    # provider options merged over the payload.
    it "names the requested voice and accepts the pcm format" do
      options = JSON.parse(%({"generationConfig": {"temperature": 0.5}})).as_h
      payload = protocol.render_speech_payload("Hello", model: MODEL, voice: "Puck", format: "pcm",
        provider_options: options).as(GeminiSpec::Payload)

      config = payload["generationConfig"]
      config["speechConfig"]["voiceConfig"]["prebuiltVoiceConfig"]["voiceName"].should eq("Puck")
      config["temperature"].should eq(0.5)
      config["responseModalities"].should eq(JSON.parse(%(["AUDIO"])))
    end

    # Addition.
    it "refuses a format other than pcm" do
      expect_raises(ArgumentError, %(Gemini speech returns PCM audio and does not accept format "mp3")) do
        protocol.render_speech_payload("Hello", model: MODEL, voice: nil, format: "mp3")
      end
    end
  end

  # Addition.
  describe "#speech_url" do
    it "generates content with the speech model" do
      protocol.speech_url(model: MODEL).should eq("models/gemini-2.5-flash-preview-tts:generateContent")
    end
  end

  describe "#parse_speech_response" do
    it "decodes Gemini inline audio data" do
      speech = protocol.parse_speech_response(response(audio_body), model: MODEL, voice: nil, format: nil)

      String.new(speech.to_blob).should eq("pcm bytes")
      speech.model.should eq("gemini-2.5-flash-preview-tts")
      speech.voice.should eq("Kore")
      speech.format.should eq("pcm")
      speech.mime_type.should eq("audio/pcm")
    end

    it "reads the prompt and audio token counts" do
      usage = %({"promptTokenCount": 11, "candidatesTokenCount": 108, "totalTokenCount": 119,
        "promptTokensDetails": [{"modality": "TEXT", "tokenCount": 11}],
        "candidatesTokensDetails": [{"modality": "AUDIO", "tokenCount": 108}]})

      speech = protocol.parse_speech_response(response(audio_body(usage)), model: MODEL, voice: nil, format: nil)

      speech.tokens.input.should eq(11)
      speech.tokens.output.should eq(108)
    end

    it "raises a clear error for unexpected responses" do
      expect_raises(CrystalLLM::Error, "Unexpected response format from Gemini speech generation API") do
        protocol.parse_speech_response(response("{}"), model: MODEL, voice: nil, format: nil)
      end
    end

    # Addition.
    it "keeps the voice the caller chose and leaves unreported tokens unknown" do
      speech = protocol.parse_speech_response(response(audio_body), model: MODEL, voice: "Puck", format: "pcm")

      speech.voice.should eq("Puck")
      speech.tokens.input.should be_nil
      speech.tokens.output.should be_nil
    end
  end

  describe "#render_voice_config" do
    it "names a stored custom voice or a voice key directly" do
      GeminiSpec.protocol.render_voice_config("voice_abc123").should eq(json_hash(%({"voice": "voice_abc123"})))
      GeminiSpec.protocol.render_voice_config("voicekey_abc123").should eq(json_hash(%({"voice": "voicekey_abc123"})))
    end

    it "keeps prebuilt voices in the prebuilt voice config" do
      GeminiSpec.protocol.render_voice_config("Puck")
        .should eq(json_hash(%({"prebuiltVoiceConfig": {"voiceName": "Puck"}})))
    end
  end

  # Additions: the operation through the provider and a local server.
  describe "#speak" do
    it "posts the payload to the model and returns the audio" do
      usage = %({"promptTokenCount": 11, "candidatesTokenCount": 108})

      GeminiSpec.with_server(FakeLLM.json(audio_body(usage))) do |provider, requests|
        speech = provider.speak("Hello", model: GeminiSpec.model(MODEL), voice: "Puck", format: nil)

        requests.size.should eq(1)
        requests.first.method.should eq("POST")
        requests.first.resource.should eq("/v1beta/models/gemini-2.5-flash-preview-tts:generateContent")
        requests.first.headers["x-goog-api-key"].should eq("test-key")
        sent = JSON.parse(requests.first.body)
        sent["contents"][0]["parts"][0]["text"].should eq("Hello")
        sent["generationConfig"]["speechConfig"]["voiceConfig"]["prebuiltVoiceConfig"]["voiceName"]
          .should eq("Puck")
        sent["model"].should eq(MODEL)
        String.new(speech.to_blob).should eq("pcm bytes")
        speech.voice.should eq("Puck")
        speech.format.should eq("pcm")
        speech.tokens.input.should eq(11)
        speech.tokens.output.should eq(108)
      end
    end

    it "raises when the answer carries no audio" do
      GeminiSpec.with_server(FakeLLM.json(%({"candidates": [{"content": {"parts": [{"text": "No"}]}}]}))) do |provider, _|
        expect_raises(CrystalLLM::Error, "Unexpected response format from Gemini speech generation API") do
          provider.speak("Hello", model: GeminiSpec.model(MODEL), voice: nil, format: nil)
        end
      end
    end

    it "names a stored custom voice or a voice key directly" do
      %w[voice_abc123 voicekey_abc123].each do |voice|
        protocol.render_voice_config(voice).should eq({"voice" => JSON::Any.new(voice)})
      end
    end

    it "keeps prebuilt voices in the prebuilt voice config" do
      protocol.render_voice_config("Puck")
        .should eq(JSON.parse(%({"prebuiltVoiceConfig": {"voiceName": "Puck"}})).as_h)
    end

    it "does not stream speech" do
      GeminiSpec.with_server(FakeLLM.json(audio_body)) do |provider, requests|
        expect_raises(CrystalLLM::Error, /doesn't support streaming speech/) do
          provider.speak("Hello", model: GeminiSpec.model(MODEL), voice: nil, format: nil) { |_chunk| }
        end
        requests.should be_empty
      end
    end
  end
end
