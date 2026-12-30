# ported from spec/ruby_llm/protocols/elevenlabs/transcription_spec.rb @ ruby_llm 2.3.0.

require "../elevenlabs_helper"

private def protocol
  ElevenLabsSpec.protocol
end

private def file_part : CrystalLLM::Transport::Multipart::FilePart
  CrystalLLM::Transport::Multipart::FilePart.new(IO::Memory.new(AudioSpec.wav), "audio/wav", "ruby.wav")
end

private def render(part = file_part, **options)
  protocol.render_transcription_payload(part, **options).as(CrystalLLM::Transport::Multipart::Form)
end

describe CrystalLLM::Protocols::ElevenLabs::Transcription do
  describe "#transcription_url" do
    it "posts to the speech-to-text endpoint" do
      protocol.transcription_url.should eq("v1/speech-to-text")
    end
  end

  describe "#render_transcription_payload" do
    it "sends the model id and the file" do
      part = file_part
      payload = render(part, model: "scribe_v2", language: nil)

      payload.keys.should eq(%w[model_id file])
      payload["model_id"].should eq("scribe_v2")
      payload["file"].as(CrystalLLM::Transport::Multipart::FilePart).should be(part)
    end

    it "passes the language hint as a language code" do
      render(model: "scribe_v2", language: "en")["language_code"].should eq("en")
    end

    it "turns on diarization and caps the speakers when speaker names are given" do
      payload = render(model: "scribe_v2", language: nil, speaker_names: %w[Alice Bob])

      payload["diarize"].should be_true
      payload["num_speakers"].should eq(2)
    end

    it "leaves the number of speakers open when no names are given" do
      payload = render(model: "scribe_v2", language: nil, speaker_names: [] of String)

      payload["diarize"].should be_true
      payload.has_key?("num_speakers").should be_false
    end

    it "leaves diarization alone without speaker names" do
      payload = render(model: "scribe_v2", language: nil)

      payload.has_key?("diarize").should be_false
      payload.has_key?("num_speakers").should be_false
    end

    it "asks for word or character timestamps through format" do
      render(model: "scribe_v2", language: nil, format: "character")["timestamps_granularity"].should eq("character")
    end

    it "passes temperature and provider options through" do
      payload = render(model: "scribe_v2", language: nil, temperature: 0.2,
        provider_options: AudioSpec.options(%({"keyterms": ["CrystalLLM"], "tag_audio_events": true})))

      payload["temperature"].should eq(0.2)
      payload["keyterms"].should eq(["CrystalLLM"])
      payload["tag_audio_events"].should be_true
    end
  end

  describe "#render_transcription_options" do
    it "asks for a timestamp granularity, or word timestamps when streaming" do
      protocol.render_transcription_options(timestamps: nil).should be_empty
      protocol.render_transcription_options(timestamps: :character, format: "character")
        .should eq(AudioSpec.options(%({"timestamps_granularity": "character"})))
      protocol.render_transcription_options(timestamps: "word", streaming: true)
        .should eq(AudioSpec.options(%({"include_timestamps": true})))
    end

    it "refuses a granularity it has no word for, or one that disagrees with format" do
      expect_raises(ArgumentError, "ElevenLabs timestamps must be none, word, character and match format") do
        protocol.render_transcription_options(timestamps: "segment")
      end
      expect_raises(ArgumentError, "ElevenLabs timestamps must be word and match format when provided") do
        protocol.render_transcription_options(timestamps: "character", streaming: true)
      end
      expect_raises(ArgumentError, /match format/) do
        protocol.render_transcription_options(timestamps: "word", format: "character")
      end
    end
  end

  it "names the options it has no way to carry" do
    protocol.rejected_options("transcribe").should eq(%w[prompt speaker_references])
  end

  describe "#parse_transcription_response" do
    it "reads the transcript, language, duration, and word timestamps" do
      response = AudioSpec.response(JSON.parse(<<-JSON))
        {"language_code": "en", "language_probability": 0.98, "text": "Hello world!", "audio_duration_secs": 10.5,
         "words": [{"text": "Hello", "start": 0, "end": 0.5, "type": "word", "speaker_id": "speaker_1"}]}
        JSON

      transcription = protocol.parse_transcription_response(response, model: "scribe_v2")

      transcription.text.should eq("Hello world!")
      transcription.model.should eq("scribe_v2")
      transcription.language.should eq("en")
      transcription.duration.should eq(10.5)
      transcription.tokens.audio_seconds.should eq(10.5)
      word = transcription.words.not_nil!.first
      word["speaker_id"].should eq("speaker_1")
      word["type"].should eq("word")
    end
  end

  it "uploads the audio as a multipart form with the model id" do
    reply = FakeLLM.json({text: "Ruby.", language_code: "eng", audio_duration_secs: 0.5})
    AudioSpec.with_base(reply) do |base, requests|
      ElevenLabsSpec.register(base)
      transcription = CrystalLLM.transcribe(AudioSpec.attachment, model: "scribe_v2", provider: :elevenlabs,
        language: "en", speaker_names: ["Speaker"])

      requests.first.resource.should eq("/v1/speech-to-text")
      requests.first.headers["Content-Type"].should start_with("multipart/form-data")
      body = requests.first.body
      {"model_id" => "scribe_v2", "language_code" => "en", "diarize" => "true", "num_speakers" => "1"}
        .each { |name, value| body.should contain(%(name="#{name}"\r\n\r\n#{value}\r\n)) }
      body.should contain(%(name="file"; filename="ruby.wav"))
      transcription.text.should eq("Ruby.")
      transcription.language.should eq("eng")
    end
  end
end
