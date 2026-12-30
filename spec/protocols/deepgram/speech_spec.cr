# ported from spec/ruby_llm/protocols/deepgram/speech_spec.rb @ ruby_llm 2.3.0.

require "../deepgram_helper"

private def protocol
  DeepgramSpec.protocol
end

private def query_for(url : String) : Hash(String, String)
  AudioSpec.query(url).to_h
end

describe CrystalLLM::Protocols::Deepgram::Speech do
  describe "#speech_url" do
    it "posts to the speak endpoint with the model in the query" do
      url = protocol.speech_url(model: "aura-2-thalia-en")

      url.should start_with("v1/speak?")
      query_for(url)["model"].should eq("aura-2-thalia-en")
    end

    it "defaults to mp3, which needs no container" do
      params = query_for(protocol.speech_url(model: "aura-2-thalia-en"))

      params["encoding"].should eq("mp3")
      params.has_key?("container").should be_false
    end

    it "wraps linear16 in a WAV header for wav and leaves it bare for pcm" do
      wav = query_for(protocol.speech_url(model: "aura-2-thalia-en", format: "wav"))
      pcm = query_for(protocol.speech_url(model: "aura-2-thalia-en", format: "pcm"))

      wav.should eq({"model" => "aura-2-thalia-en", "encoding" => "linear16", "container" => "wav"})
      pcm.should eq({"model" => "aura-2-thalia-en", "encoding" => "linear16", "container" => "none"})
    end

    it "passes a Deepgram encoding name through untouched" do
      query_for(protocol.speech_url(model: "aura-2-thalia-en", format: "linear16"))["encoding"].should eq("linear16")
    end

    it "takes provider options as query parameters" do
      params = query_for(protocol.speech_url(model: "aura-2-thalia-en",
        provider_options: AudioSpec.options(%({"sample_rate": 48000, "container": null}))))

      params["sample_rate"].should eq("48000")
      params.has_key?("container").should be_false
    end
  end

  describe "#speech_model_for" do
    it "keeps the model as it stands when no voice was asked for" do
      protocol.speech_model_for("aura-2-thalia-en", nil).should eq("aura-2-thalia-en")
    end

    it "swaps the voice segment of the model id" do
      protocol.speech_model_for("aura-2-thalia-en", "zeus").should eq("aura-2-zeus-en")
      protocol.speech_model_for("aura-asteria-en", "orion").should eq("aura-orion-en")
    end

    it "takes a voice that already names a whole model" do
      protocol.speech_model_for("aura-2-thalia-en", "aura-2-celeste-es").should eq("aura-2-celeste-es")
      protocol.speech_model_for("nova-3", "zeus").should eq("zeus")
    end
  end

  describe "#voice_for" do
    it "reads the voice out of the model id" do
      protocol.voice_for("aura-2-thalia-en").should eq("thalia")
      protocol.voice_for("aura-asteria-en").should eq("asteria")
    end

    it "has no voice to report for a model id without one" do
      protocol.voice_for("nova-3").should be_nil
    end
  end

  describe "#render_speech_payload" do
    it "sends the text alone, since Deepgram takes its options in the query" do
      payload = protocol.render_speech_payload("Hello", model: "aura-2-thalia-en", voice: nil, format: nil)

      payload.should eq(AudioSpec.options(%({"text": "Hello"})))
    end
  end

  describe "#parse_speech_response" do
    it "keeps the raw audio bytes and reports the default container" do
      speech = protocol.parse_speech_response(AudioSpec.response("audio bytes"), model: "aura-2-thalia-en",
        voice: "thalia", format: nil)

      speech.to_blob.should eq("audio bytes".to_slice)
      speech.model.should eq("aura-2-thalia-en")
      speech.voice.should eq("thalia")
      speech.format.should eq("mp3")
      speech.mime_type.should eq("audio/mpeg")
    end

    it "reports the container that was actually requested" do
      speech = protocol.parse_speech_response(AudioSpec.response("audio bytes"), model: "aura-2-zeus-en",
        voice: "zeus", format: "wav")

      speech.format.should eq("wav")
      speech.mime_type.should eq("audio/wav")
    end
  end

  describe "#speak" do
    it "counts the characters it is billed by" do
      AudioSpec.with_base(FakeLLM::Reply.new(body: "mp3", content_type: "audio/mpeg")) do |base, _requests|
        DeepgramSpec.register(base)

        speech = CrystalLLM.speak("Hello there", model: "aura-2-thalia-en", provider: :deepgram)

        speech.tokens.characters.should eq(11)
      end
    end

    it "streams the audio from the same endpoint, as chunks in the requested container" do
      reply = FakeLLM::Reply.new(body: "audio bytes", content_type: "audio/wav")
      AudioSpec.with_base(reply) do |base, requests|
        chunks = [] of CrystalLLM::SpeechChunk
        speech = DeepgramSpec.provider(DeepgramSpec.config(base)).speak("Ship it.",
          model: DeepgramSpec.model("aura-2-thalia-en"), voice: "zeus", format: "wav") { |chunk| chunks << chunk }

        AudioSpec.query(requests.first.resource)
          .should eq([{"model", "aura-2-zeus-en"}, {"encoding", "linear16"}, {"container", "wav"}])
        JSON.parse(requests.first.body).should eq(JSON.parse(%({"text": "Ship it."})))
        String.new(chunks.flat_map(&.data.to_a).to_unsafe, chunks.sum(&.data.size)).should eq("audio bytes")
        chunks.first.format.should eq("wav")
        chunks.first.mime_type.should eq("audio/wav")
        speech.to_blob.should eq("audio bytes".to_slice)
        speech.model.should eq("aura-2-zeus-en")
        speech.voice.should eq("zeus")
      end
    end
  end
end
