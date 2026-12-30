# ported from spec/ruby_llm/speech_spec.rb @ ruby_llm 2.3.0

require "./spec_helper"
require "./support/fake_operations"

private def audio(body : String = "audio bytes")
  FakeLLM::Reply.new(body: body, content_type: "audio/mpeg")
end

describe CrystalLLM::Speech do
  describe ".speak" do
    it "can speak" do
      FakeOps.with_server(audio) do |requests|
        speech = CrystalLLM.speak("Hello, welcome to CrystalLLM!", model: "tts-1", provider: :fakeops, voice: "nova",
          format: "wav", provider_options: {speed: 1.5})

        String.new(speech.data).should eq("audio bytes")
        String.new(speech.to_blob).should eq("audio bytes")
        {speech.model, speech.voice, speech.format, speech.mime_type}.should eq({"tts-1", "nova", "wav", "audio/wav"})
        speech.tokens.characters.should eq(5)
        speech.crystal_llm_usage_entries.map(&.operation).should eq(["speech"])
        {requests.first.method, requests.first.resource}.should eq({"POST", "/v1/speech"})
        FakeOps.body(requests.first).should eq(JSON.parse(%({"model": "tts-1",
          "input": "Hello, welcome to CrystalLLM!", "voice": "nova", "format": "wav", "speed": 1.5})))
      end
    end

    it "uses the configured default speech model" do
      FakeOps.with_server(audio) do |requests|
        CrystalLLM.config.default_speech_model = "default-speaker"

        speech = CrystalLLM::Speech.speak("Hello", provider: :fakeops)

        {speech.model, speech.voice, speech.format}.should eq({"default-speaker", "default-voice", "mp3"})
        FakeOps.body(requests.first).should eq(JSON.parse(%({"model": "default-speaker", "input": "Hello"})))
      end
    end

    it "works from a context with its own default speech model" do
      FakeOps.with_server(audio) do |requests|
        CrystalLLM.config.default_speech_model = "default-speaker"
        context = CrystalLLM.context { |config| config.default_speech_model = "context-speaker" }

        context.speak("Hello", provider: :fakeops).model.should eq("context-speaker")
        FakeOps.body(requests.first)["model"].should eq("context-speaker")
      end
    end

    it "takes the format as a Symbol" do
      FakeOps.with_server(audio) do |requests|
        CrystalLLM.speak("Hello", model: "tts-1", provider: :fakeops, format: :opus).mime_type.should eq("audio/opus")
        FakeOps.body(requests.first)["format"].should eq("opus")
      end
    end

    it "yields consecutive chunks and returns the complete speech" do
      FakeOps.with_server(audio("0123456789")) do |requests|
        chunks = [] of CrystalLLM::SpeechChunk

        speech = CrystalLLM.speak("Welcome back.", model: "tts-1", provider: :fakeops) { |chunk| chunks << chunk }

        chunks.should_not be_empty
        chunks.map { |chunk| String.new(chunk.data) }.join.should eq("0123456789")
        chunks.map(&.format).uniq!.should eq(["mp3"])
        chunks.map(&.mime_type).uniq!.should eq(["audio/mpeg"])
        String.new(speech.to_blob).should eq("0123456789")
        requests.first.resource.should eq("/v1/speech/stream")
      end
    end

    it "rejects a block for a speech protocol without streaming support" do
      FakeLLM.register
      CrystalLLM.config.fake_api_key = "fake-key"

      expect_raises(CrystalLLM::Error, /doesn't support/) do
        CrystalLLM.speak("Hello", model: "fake-1", provider: :fake, assume_model_exists: true) { |_chunk| }
      end
    end

    it "validates model existence" do
      expect_raises(CrystalLLM::ModelNotFoundError) { CrystalLLM.speak("Hello", model: "invalid-speech-model") }
    end
  end

  describe "#save" do
    it "writes the audio bytes" do
      speech = CrystalLLM::Speech.new(data: "audio bytes", model: "tts-1")
      path = File.tempname("speech", ".mp3")
      begin
        speech.save(path).should eq(path)
        File.read(path).should eq("audio bytes")
      ensure
        File.delete(path) if File.exists?(path)
      end
    end
  end

  describe "#mime_type" do
    it "uses the format when no explicit MIME type is provided" do
      CrystalLLM::Speech.new(data: "audio bytes", model: "tts-1", format: "wav").mime_type.should eq("audio/wav")
      CrystalLLM::Speech.new(data: "audio bytes", model: "tts-1", format: "ulaw").mime_type.should eq("audio/ulaw")
      CrystalLLM::Speech.new(data: "audio bytes", model: "tts-1", format: nil).mime_type.should eq("audio/mpeg")
      CrystalLLM::Speech.new(data: "audio bytes", model: "tts-1", format: "pcm", mime_type: "audio/L16").mime_type
        .should eq("audio/L16")
    end
  end

  describe "#tokens and #cost" do
    it "reports the usage it was built with" do
      speech = CrystalLLM::Speech.new(data: "audio".to_slice, model: "an-unknown-speech-model", input_tokens: 3,
        output_tokens: 40, characters: 12)

      {speech.tokens.input, speech.tokens.output, speech.tokens.characters}.should eq({3, 40, 12})
      speech.cost.total.should be_nil
      speech.inspect
        .should eq(%(#<CrystalLLM::Speech model: "an-unknown-speech-model", format: "mp3", data: "5 bytes">))
    end
  end
end

describe CrystalLLM::SpeechChunk do
  it "holds a copy of its bytes and the format they are in" do
    bytes = "abc".to_slice.dup
    chunk = CrystalLLM::SpeechChunk.new(data: bytes, format: :wav)
    bytes[0] = 'z'.ord.to_u8

    String.new(chunk.data).should eq("abc")
    String.new(chunk.to_blob).should eq("abc")
    {chunk.format, chunk.mime_type}.should eq({"wav", "audio/wav"})
    CrystalLLM::SpeechChunk.new(data: "abc", format: "ulaw").mime_type.should eq("audio/ulaw")
    CrystalLLM::SpeechChunk.new(data: "abc", format: "pcm", mime_type: "audio/L16").mime_type.should eq("audio/L16")
    chunk.inspect.should eq(%(#<CrystalLLM::SpeechChunk format: "wav", data: "3 bytes">))
  end
end
