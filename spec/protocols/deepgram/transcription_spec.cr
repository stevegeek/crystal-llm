# ported from spec/ruby_llm/protocols/deepgram/transcription_spec.rb @ ruby_llm 2.3.0.

require "../deepgram_helper"

private def protocol
  DeepgramSpec.protocol
end

private def query_for(url : String) : Hash(String, String)
  AudioSpec.query(url).to_h
end

# Shaped after the pre-recorded audio response at
# https://developers.deepgram.com/docs/pre-recorded-audio
private BODY = <<-JSON
  {"metadata": {"request_id": "2479c8c8-8185-40ac-9ac6-f0874419f793", "duration": 25.933313, "channels": 1,
     "model_info": {"30089e05-99d1-4376-b32e-c263170674af": {
       "name": "2-general-nova", "version": "2024-01-09.29447", "arch": "nova-3"}}},
   "results": {
     "channels": [{"detected_language": "en", "alternatives": [{
       "transcript": "Yeah. As as much as it is worth celebrating the first spacewalk.", "confidence": 0.99902344,
       "words": [{"word": "yeah", "start": 0.08, "end": 0.32, "confidence": 0.9975586,
                  "punctuated_word": "Yeah.", "speaker": 0, "speaker_confidence": 0.5853265}]}]}],
     "utterances": [{"start": 0.08, "end": 25.52, "confidence": 0.99, "channel": 0, "speaker": 0,
       "transcript": "Yeah. As as much as it is worth celebrating the first spacewalk."}]}}
  JSON

private def parse(body : String = BODY,
                  language : CrystalLLM::Transcription::Language? = nil) : CrystalLLM::Transcription
  protocol.parse_transcription_response(AudioSpec.response(JSON.parse(body)), model: "nova-3", language: language)
end

describe CrystalLLM::Protocols::Deepgram::Transcription do
  describe "#transcription_url" do
    it "posts to the listen endpoint with the model in the query" do
      protocol.transcription_url(model: "nova-3").should start_with("v1/listen?")
      query_for(protocol.transcription_url(model: "nova-3"))["model"].should eq("nova-3")
    end

    it "asks for smart formatting and utterances by default" do
      params = query_for(protocol.transcription_url(model: "nova-3"))

      params["smart_format"].should eq("true")
      params["utterances"].should eq("true")
    end

    it "passes the language hint through" do
      query_for(protocol.transcription_url(model: "nova-3", language: "es"))["language"].should eq("es")
    end

    it "repeats the key for several languages, and reports none of them as the language spoken" do
      protocol.transcription_url(model: "nova-3", language: %w[en es]).should contain("language=en&language=es")
      CrystalLLM::Transcription.known_language(%w[en es]).should be_nil
      CrystalLLM::Transcription.known_language("en").should eq("en")
    end

    it "leaves the language out when none was given" do
      protocol.transcription_url(model: "nova-3").should_not contain("language")
    end

    it "repeats the key of a list of key terms" do
      url = protocol.transcription_url(model: "nova-3",
        provider_options: AudioSpec.options(%({"keyterm": ["RubyLLM", "Faraday"]})))

      AudioSpec.query(url).select { |(name, _)| name == "keyterm" }.map(&.last).should eq(%w[RubyLLM Faraday])
    end
  end

  describe "#transcription_params" do
    it "turns on the current diarizer when speaker names are given" do
      protocol.transcription_params(model: "nova-3", speaker_names: %w[Alice Bob])["diarize_model"]
        .should eq("latest")
    end

    it "leaves diarization alone without speaker names" do
      protocol.transcription_params(model: "nova-3").has_key?("diarize_model").should be_false
    end

    it "sends the prompt as a key term" do
      protocol.transcription_params(model: "nova-3", prompt: "RubyLLM")["keyterm"]
        .should eq(JSON.parse(%(["RubyLLM"])))
    end

    it "leaves key terms out without a prompt" do
      protocol.transcription_params(model: "nova-3").has_key?("keyterm").should be_false
    end

    it "takes provider options as query parameters" do
      params = protocol.transcription_params(model: "nova-3",
        provider_options: AudioSpec.options(%({"paragraphs": true, "keyterm": ["RubyLLM", "Faraday"]})))

      params["paragraphs"].should eq(true)
      params["keyterm"].should eq(JSON.parse(%(["RubyLLM", "Faraday"])))
    end

    it "lets provider options override the defaults" do
      params = protocol.transcription_params(model: "nova-3",
        provider_options: AudioSpec.options(%({"utterances": false})))

      params["utterances"].should eq(false)
    end
  end

  describe "#render_transcription_options" do
    it "takes word timestamps, which Deepgram always returns" do
      protocol.render_transcription_options(timestamps: nil).should be_empty
      protocol.render_transcription_options(timestamps: :word).should be_empty
      protocol.render_transcription_options(timestamps: "word", streaming: true).should be_empty
    end

    it "refuses any other granularity" do
      expect_raises(ArgumentError, "Deepgram transcription timestamps must be word") do
        protocol.render_transcription_options(timestamps: "segment")
      end
      expect_raises(ArgumentError, "Deepgram transcription timestamps must be word") do
        protocol.render_transcription_options(timestamps: %w[word])
      end
    end
  end

  it "names the options it has no way to carry" do
    protocol.rejected_options("transcribe").should eq(%w[format temperature speaker_references named_speakers])
    protocol.rejected_options("embed").should be_empty
  end

  describe "#render_transcription_payload" do
    it "sends a remote url as a JSON pointer for Deepgram to fetch" do
      attachment = CrystalLLM::Attachment.new("https://dpgr.am/spacewalk.wav")

      protocol.render_transcription_payload(attachment)
        .should eq(AudioSpec.options(%({"url": "https://dpgr.am/spacewalk.wav"})))
    end

    it "sends a local file as raw bytes" do
      AudioSpec.with_file do |path|
        payload = protocol.render_transcription_payload(CrystalLLM::Attachment.new(path)).as(String)

        payload.byte_slice(0, 4).should eq("RIFF")
        payload.to_slice.should eq(AudioSpec.wav)
      end
    end
  end

  describe "#parse_transcription_response" do
    it "reads the transcript out of the first alternative of the first channel" do
      transcription = parse

      transcription.text.should eq("Yeah. As as much as it is worth celebrating the first spacewalk.")
      transcription.model.should eq("nova-3")
    end

    it "reads the duration from the metadata and the detected language from the channel" do
      transcription = parse

      transcription.duration.should eq(25.933313)
      transcription.tokens.audio_seconds.should eq(25.933313)
      transcription.language.should eq("en")
    end

    it "falls back to the requested language when Deepgram detected none" do
      plain = %({"results": {"channels": [{"alternatives": [{"transcript": "x"}]}]}})

      parse(plain, "en").language.should eq("en")
    end

    it "prefers the language Deepgram detected" do
      parse(BODY, "de").language.should eq("en")
    end

    it "keeps the words and the utterances Deepgram timed" do
      transcription = parse

      word = transcription.words.not_nil!.first
      word["word"].should eq("yeah")
      word["speaker"].should eq(0)
      word["punctuated_word"].should eq("Yeah.")
      segment = transcription.segments.not_nil!.first
      segment["speaker"].should eq(0)
      segment["start"].should eq(0.08)
    end

    it "survives a response with no results" do
      transcription = parse("{}")

      transcription.text.should be_nil
      transcription.words.should be_nil
    end
  end
end
