# ported from spec/ruby_llm/speech_custom_voices_spec.rb @ ruby_llm 2.3.0
#
# A local server answers the requests webmock stubs upstream.
require "./spec_helper"
require "./support/stub_server"

private SAMPLE  = File.expand_path("fixtures/ruby.wav", __DIR__)
private ENCODED = Base64.strict_encode(File.read(SAMPLE))

private def j(value) : JSON::Any
  JSON.parse(value.to_json)
end

describe CrystalLLM::Speech do
  it "speaks in a Voice by its id" do
    StubServer.with("elevenlabs") do |context, stubs|
      voice = CrystalLLM::Voice.new(id: "c38kUX8pkfYO2kHyqfFy", provider: "elevenlabs", name: "Narrator")
      request = stubs.on("POST", "/v1/text-to-speech/c38kUX8pkfYO2kHyqfFy?output_format=mp3_44100_128", "audio",
        content_type: "audio/mpeg")

      speech = CrystalLLM.speak("Hello", voice: voice, model: "eleven_multilingual_v2", provider: :elevenlabs,
        assume_model_exists: true, context: context)

      request.count.should eq(1)
      speech.voice.should eq("c38kUX8pkfYO2kHyqfFy")
    end
  end

  it "sends an OpenAI custom voice id as a voice object" do
    StubServer.with("openai") do |context, stubs|
      request = stubs.on("POST", "/v1/audio/speech", "audio", content_type: "audio/mpeg")

      CrystalLLM.speak("Hello", voice: "voice_1234", model: "gpt-4o-mini-tts", provider: :openai, context: context)

      request.body["voice"].should eq(j({id: "voice_1234"}))
    end
  end

  it "sends an OpenAI custom voice as a voice object through Chat Completions too" do
    StubServer.with("openai") do |context, stubs|
      context.config.openai_protocol = "chat_completions"
      request = stubs.on("POST", "/v1/audio/speech", "audio", content_type: "audio/mpeg")

      CrystalLLM.speak("Hello", voice: "voice_1234", model: "gpt-4o-mini-tts", provider: :openai, context: context)

      request.body["voice"].should eq(j({id: "voice_1234"}))
    end
  end

  it "lets an OpenAI voice in provider options win over a custom voice id" do
    StubServer.with("openai") do |context, stubs|
      request = stubs.on("POST", "/v1/audio/speech", "audio", content_type: "audio/mpeg")

      speech = CrystalLLM.speak("Hello", voice: "voice_1234", model: "gpt-4o-mini-tts", provider: :openai,
        context: context, provider_options: {voice: {id: "voice_override"}})

      request.body["voice"].should eq(j({id: "voice_override"}))
      speech.voice.should eq("voice_override")
    end
  end

  it "reports an OpenAI voice given in provider options with string keys" do
    StubServer.with("openai") do |context, stubs|
      request = stubs.on("POST", "/v1/audio/speech", "audio", content_type: "audio/mpeg")

      speech = CrystalLLM.speak("Hello", model: "gpt-4o-mini-tts", provider: :openai, context: context,
        provider_options: {"voice" => "nova"})

      request.requests.first.body.scan(%("voice")).size.should eq(1)
      request.body["voice"].should eq("nova")
      speech.voice.should eq("nova")
    end
  end

  it "keeps OpenAI built-in voices as names" do
    StubServer.with("openai") do |context, stubs|
      request = stubs.on("POST", "/v1/audio/speech", "audio", content_type: "audio/mpeg")

      CrystalLLM.speak("Hello", voice: "nova", model: "gpt-4o-mini-tts", provider: :openai, context: context)

      request.body["voice"].should eq("nova")
    end
  end

  it "sends a Mistral voice sample as reference audio" do
    StubServer.with("mistral") do |context, stubs|
      request = stubs.on("POST", "/v1/audio/speech", {audio_data: Base64.strict_encode("audio")})

      speech = CrystalLLM.speak("Hello", voice_sample: SAMPLE, model: "voxtral-mini-tts-latest", provider: :mistral,
        context: context)

      request.body["ref_audio"].should eq(ENCODED)
      request.body.as_h.has_key?("voice_id").should be_false
      speech.data.should eq("audio".to_slice)
    end
  end

  it "sends an OpenRouter voice sample as an input reference" do
    StubServer.with("openrouter") do |context, stubs|
      request = stubs.on("POST", "/api/v1/audio/speech", "audio", content_type: "audio/mpeg")

      CrystalLLM.speak("Hello", voice_sample: SAMPLE, model: "mistralai/voxtral-mini-tts-2603", provider: :openrouter,
        context: context)

      request.body["input_references"].should eq(
        j([{type: "input_audio", input_audio: {data: "data:audio/wav;base64,#{ENCODED}"}}]))
    end
  end

  it "passes a voice sample URL to OpenRouter as a URL" do
    StubServer.with("openrouter") do |context, stubs|
      request = stubs.on("POST", "/api/v1/audio/speech", "audio", content_type: "audio/mpeg")

      CrystalLLM.speak("Hello", voice_sample: "https://example.com/me.wav", model: "mistralai/voxtral-mini-tts-2603",
        provider: :openrouter, context: context)

      request.body["input_references"][0]["input_audio"].should eq(j({url: "https://example.com/me.wav"}))
    end
  end

  it "rejects a voice sample on providers that cannot carry one" do
    StubServer.with("openai") do |context|
      expect_raises(ArgumentError, "OpenAI speak does not accept voice_sample") do
        CrystalLLM.speak("Hello", voice_sample: SAMPLE, model: "gpt-4o-mini-tts", provider: :openai, context: context)
      end
    end
  end
end
