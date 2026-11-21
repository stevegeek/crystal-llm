# ported from spec/ruby_llm/protocols/azure/speech/transcription_spec.rb @ ruby_llm 2.2.3
#
# `language:` and `prompt:` are one String each in CrystalLLM: the examples
# that pass several give them in `provider_options:`.
require "../../../spec_helper"
require "../../../support/azure_provider"

private def protocol : CrystalLLM::Protocols::Azure::Speech
  CrystalLLM::Protocols::Azure::Speech.new(AzureSpec.provider("https://contoso.services.ai.azure.com"))
end

private def response(body, headers : Hash(String, String) = {} of String => String) : CrystalLLM::Transport::Response
  AzureSpec.response(body, headers: headers)
end

describe CrystalLLM::Protocols::Azure::Speech::Transcription do
  describe "#render_transcription_definition" do
    it "turns the profanity filter off by default" do
      protocol.render_transcription_definition.should eq(AzureSpec.json({profanityFilterMode: "None"}).as_h)
    end

    it "sends one language as a single locale" do
      protocol.render_transcription_definition(language: "it-IT")["locales"].should eq(AzureSpec.json(["it-IT"]))
    end

    it "sends several languages as candidates to identify the spoken one from" do
      definition = protocol.render_transcription_definition(
        provider_options: AzureSpec.json({locales: %w[en-US it-IT]}).as_h)

      definition["locales"].should eq(AzureSpec.json(%w[en-US it-IT]))
    end

    it "turns on diarization when speaker names are given" do
      protocol.render_transcription_definition(speaker_names: [] of String)["diarization"]
        .should eq(AzureSpec.json({enabled: true}))
    end

    it "sends the prompt as a phrase list" do
      protocol.render_transcription_definition(prompt: "RubyLLM")["phraseList"]
        .should eq(AzureSpec.json({phrases: ["RubyLLM"]}))
      protocol.render_transcription_definition(
        provider_options: AzureSpec.json({phraseList: {phrases: %w[RubyLLM Zeitwerk]}}).as_h)["phraseList"]
        .should eq(AzureSpec.json({phrases: %w[RubyLLM Zeitwerk]}))
    end

    it "lets provider options override the defaults" do
      definition = protocol.render_transcription_definition(
        provider_options: AzureSpec.json({profanityFilterMode: "Masked"}).as_h)

      definition["profanityFilterMode"].should eq("Masked")
    end
  end

  describe "#render_transcription_payload" do
    it "sends the audio and the definition as JSON" do
      part = CrystalLLM::Transport::Multipart::FilePart.new(IO::Memory.new("audio"), "audio/wav", "ruby.wav")

      form = protocol.render_transcription_payload(part, model: "fast-transcription", language: "en-US")
        .as(CrystalLLM::Transport::Multipart::Form)

      form.keys.should eq(%w[audio definition])
      form["audio"].as(CrystalLLM::Transport::Multipart::FilePart).should be(part)
      JSON.parse(form["definition"].as(String))
        .should eq(AzureSpec.json({profanityFilterMode: "None", locales: ["en-US"]}))
    end
  end

  describe "#render_transcription_options" do
    it "accepts word timestamps, which Azure always returns" do
      protocol.render_transcription_options(timestamps: :word).should be_empty
      protocol.render_transcription_options(timestamps: nil).should be_empty
    end

    it "rejects other granularities" do
      expect_raises(ArgumentError) { protocol.render_transcription_options(timestamps: :segment) }
    end
  end

  describe "#parse_transcription_response" do
    it "reads the transcript, language, duration, and timing" do
      transcription = protocol.parse_transcription_response(response({
        durationMilliseconds: 3700,
        combinedPhrases:      [{text: "Ruby rocks."}],
        phrases:              [{
          offsetMilliseconds: 110, durationMilliseconds: 1200, text: "Ruby rocks.", locale: "en-US", speaker: 1,
          words: [{text: "Ruby", offsetMilliseconds: 110, durationMilliseconds: 560}],
        }],
      }), model: "fast-transcription")

      {transcription.text, transcription.model, transcription.language, transcription.duration}
        .should eq({"Ruby rocks.", "fast-transcription", "en-US", 3.7})
      transcription.tokens.audio_seconds.should eq(3.7)
      segment = transcription.segments.not_nil!.first
      {segment.text, segment.speaker, segment.start, segment.end}.should eq({"Ruby rocks.", "1", 0.11, 1.31})
      word = transcription.words.not_nil!.first
      {word.text, word.speaker, word.start, word.end}.should eq({"Ruby", "1", 0.11, 0.67})
    end

    it "counts the whole seconds Azure bills, keeping the recording length as the duration" do
      transcription = protocol.parse_transcription_response(
        response({durationMilliseconds: 3700, combinedPhrases: [{text: "Ruby."}], phrases: [] of String},
          {"csp-billing-usage" => "CognitiveServices.SpeechServices.BatchSpeechtoTextSync=4"}),
        model: "fast-transcription")

      transcription.duration.should eq(3.7)
      transcription.tokens.audio_seconds.should eq(4.0)
    end

    it "returns an empty transcript for silence" do
      transcription = protocol.parse_transcription_response(
        response({durationMilliseconds: 2000, combinedPhrases: [{text: ""}], phrases: [] of String}),
        model: "fast-transcription")

      {transcription.text, transcription.language, transcription.duration}.should eq({"", nil, 2.0})
    end
  end
end
