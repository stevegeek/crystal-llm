# ported from spec/ruby_llm/protocols/elevenlabs/speech_spec.rb @ ruby_llm 2.3.0.

require "../elevenlabs_helper"

private def protocol
  ElevenLabsSpec.protocol
end

private def audio_response : CrystalLLM::Transport::Response
  CrystalLLM::Transport::Response.new(status: 200, body: "audio bytes")
end

describe CrystalLLM::Protocols::ElevenLabs::Speech do
  describe "#speech_url" do
    it "defaults to the voice the ElevenLabs quickstart uses" do
      protocol.speech_url.should eq("v1/text-to-speech/JBFqnCBsd6RMkjVDRZzb?output_format=mp3_44100_128")
    end

    it "puts the requested voice id in the path" do
      protocol.speech_url(voice: "pNInz6obpgDQGcFmaJgB")
        .should eq("v1/text-to-speech/pNInz6obpgDQGcFmaJgB?output_format=mp3_44100_128")
    end

    it "streams from the stream path" do
      protocol.speech_url(voice: "abc", streaming: true)
        .should eq("v1/text-to-speech/abc/stream?output_format=mp3_44100_128")
    end

    it "keeps a voice inside its path segment" do
      protocol.speech_url(voice: "../../v1/user?x=1#")
        .should eq("v1/text-to-speech/%2E%2E%2F%2E%2E%2Fv1%2Fuser%3Fx%3D1%23?output_format=mp3_44100_128")
    end

    it "keeps a format inside its query value" do
      protocol.speech_url(format: "mp3&x=1").should end_with("output_format=mp3%26x%3D1")
    end

    it "maps the simple format names onto ElevenLabs output formats" do
      protocol.speech_url(format: "wav").should end_with("output_format=wav_44100")
      protocol.speech_url(format: "opus").should end_with("output_format=opus_48000_128")
      protocol.speech_url(format: "pcm").should end_with("output_format=pcm_44100")
    end

    it "passes an ElevenLabs output format through untouched" do
      protocol.speech_url(format: "mp3_22050_32").should end_with("output_format=mp3_22050_32")
    end
  end

  describe "#render_speech_payload" do
    it "sends the text and the model id" do
      protocol.render_speech_payload("Hello", model: "eleven_v3", voice: nil, format: nil)
        .should eq(AudioSpec.options(%({"text": "Hello", "model_id": "eleven_v3"})))
    end

    it "merges provider options into the body" do
      payload = protocol.render_speech_payload("Hello", model: "eleven_v3", voice: nil, format: nil,
        provider_options: AudioSpec.options(%({"voice_settings": {"stability": 0.4}, "language_code": "en"})))

      payload.should eq(AudioSpec.options(
        %({"text": "Hello", "model_id": "eleven_v3", "voice_settings": {"stability": 0.4}, "language_code": "en"})))
    end
  end

  describe "#parse_speech_response" do
    it "keeps the raw audio bytes and reports the default voice and container" do
      speech = protocol.parse_speech_response(audio_response, model: "eleven_v3", voice: nil, format: nil)

      speech.to_blob.should eq("audio bytes".to_slice)
      speech.model.should eq("eleven_v3")
      speech.voice.should eq("JBFqnCBsd6RMkjVDRZzb")
      speech.format.should eq("mp3")
      speech.mime_type.should eq("audio/mpeg")
    end

    it "reports the container that was actually requested" do
      speech = protocol.parse_speech_response(audio_response, model: "eleven_v3", voice: "abc", format: "wav")

      speech.voice.should eq("abc")
      speech.format.should eq("wav")
      speech.mime_type.should eq("audio/wav")
    end

    it "reports the container behind an ElevenLabs output format" do
      speech = protocol.parse_speech_response(audio_response, model: "eleven_v3", voice: nil, format: "pcm_24000")

      speech.format.should eq("pcm")
      speech.mime_type.should eq("audio/pcm")
    end
  end

  describe "#speak" do
    it "counts the characters it is billed by, streamed or not" do
      AudioSpec.with_base(FakeLLM::Reply.new(body: "mp3", content_type: "audio/mpeg")) do |base, _requests|
        ElevenLabsSpec.register(base)
        model = "eleven_flash_v2_5"
        price = CrystalLLM.models.find(model, provider: :elevenlabs).pricing.characters.input.not_nil!

        speeches = [CrystalLLM.speak("Hello there", model: model, provider: :elevenlabs),
                    CrystalLLM.speak("Hello there", model: model, provider: :elevenlabs) { |_chunk| }]

        speeches.map(&.tokens.characters).should eq([11, 11])
        speeches.each { |speech| speech.cost.total.not_nil!.should be_close(11 * price / 1_000_000.0, 1e-12) }
      end
    end

    it "speaks in a Voice by its id" do
      AudioSpec.with_base(FakeLLM::Reply.new(body: "audio", content_type: "audio/mpeg")) do |base, requests|
        ElevenLabsSpec.register(base)
        voice = CrystalLLM::Voice.new(id: "c38kUX8pkfYO2kHyqfFy", provider: "elevenlabs", name: "Narrator")

        speech = CrystalLLM.speak("Hello", voice: voice, model: "eleven_multilingual_v2", provider: :elevenlabs,
          assume_model_exists: true)

        URI.parse(requests.first.resource).path.should eq("/v1/text-to-speech/c38kUX8pkfYO2kHyqfFy")
        speech.voice.should eq("c38kUX8pkfYO2kHyqfFy")
      end
    end

    it "posts the text to the voice's endpoint and reads the audio" do
      reply = FakeLLM::Reply.new(body: "audio bytes", content_type: "audio/mpeg")
      AudioSpec.with_base(reply) do |base, requests|
        ElevenLabsSpec.register(base)
        speech = CrystalLLM.speak("Ship it.", model: "eleven_v3", provider: :elevenlabs, voice: "abc")

        requests.first.resource.should eq("/v1/text-to-speech/abc?output_format=mp3_44100_128")
        requests.first.headers["xi-api-key"].should eq("elevenlabs-key")
        JSON.parse(requests.first.body).should eq(JSON.parse(%({"text": "Ship it.", "model_id": "eleven_v3"})))
        speech.to_blob.should eq("audio bytes".to_slice)
        speech.voice.should eq("abc")
      end
    end

    it "streams the audio from the stream path, as chunks in the requested container" do
      reply = FakeLLM::Reply.new(body: "audio bytes", content_type: "audio/wav")
      AudioSpec.with_base(reply) do |base, requests|
        chunks = [] of CrystalLLM::SpeechChunk
        speech = ElevenLabsSpec.provider(ElevenLabsSpec.config(base)).speak("Ship it.",
          model: CrystalLLM::Model.default("eleven_v3", "elevenlabs"), voice: nil, format: "wav") do |chunk|
          chunks << chunk
        end

        requests.first.resource.should eq("/v1/text-to-speech/JBFqnCBsd6RMkjVDRZzb/stream?output_format=wav_44100")
        chunks.sum(&.data.size).should eq("audio bytes".bytesize)
        chunks.first.format.should eq("wav")
        speech.to_blob.should eq("audio bytes".to_slice)
      end
    end
  end
end
