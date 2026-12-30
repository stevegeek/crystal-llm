# ported from the live examples of spec/ruby_llm/transcription_spec.rb @
# ruby_llm 2.3.0, replayed from their cassettes against a local server.
#
# The recording ruby_llm gives Meta has two speakers; the replayed answers are
# the ones it got, whatever audio is sent.
require "./spec_helper"
require "./support/live_cassette"
require "./support/vertexai_provider"

private AUDIO = File.join(__DIR__, "fixtures", "ruby.wav")

private def replay(name : String, provider : String,
                   & : CrystalLLM::Context, Array(TransportSpec::Request) ->) : Nil
  LiveCassette.with("transcription_basic_functionality_#{name}", provider) do |context, requests|
    yield context, requests
  end
end

# The value of the form field *name* in a multipart request.
private def field(request : TransportSpec::Request, name : String) : String?
  request.body.scrub.match(/name="#{Regex.escape(name)}"\r\n(?:[^\r]+\r\n)*\r\n(.*?)\r\n/).try(&.[1])
end

private class PricedRegistry < CrystalLLM::Models::Registry::Store
  def read : Array(CrystalLLM::Model)
    {"gemini" => 0.5, "vertexai" => 1.0}.map do |provider, rate|
      model_from(%({"id": "gemini-2.5-flash", "name": "Gemini", "provider": "#{provider}", "pricing": {"audio_tokens":
        {"standard": {"input_per_million": #{rate}, "output_per_million": #{rate * 4}}}}}))
    end
  end
end

describe CrystalLLM::Transcription do
  it "prices a Vertex AI transcription from the Vertex AI registry entry" do
    CrystalLLM.config.model_registry_store = PricedRegistry.new
    CrystalLLM::Models.reset!
    handler = ->(context : HTTP::Server::Context, _request : TransportSpec::Request) do
      VertexSpec.reply(context, {
        candidates:    [{content: {role: "model", parts: [{text: "Ruby is fun."}]}, finishReason: "STOP"}],
        usageMetadata: {promptTokenCount: 1000, candidatesTokenCount: 500, totalTokenCount: 1500},
        modelVersion:  "gemini-2.5-flash",
      })
    end

    VertexSpec.with_base(handler) do |base, _requests|
      transcription = CrystalLLM.transcribe(AUDIO, model: "gemini-2.5-flash", provider: :vertexai,
        context: CrystalLLM::Context.new(VertexSpec.config(base)))

      transcription.text.should eq("Ruby is fun.")
      transcription.model_info.not_nil!.provider.should eq("vertexai")
      transcription.cost.total.not_nil!.should be_close(0.003, 1e-12)
      entries = transcription.crystal_llm_usage_entries
      entries.map(&.provider).should eq(["vertexai"])
      entries.first.cost.total.should eq(transcription.cost.total)
    end
  end

  describe "with a language hint" do
    {
      {"cohere", "cohere-transcribe-03-2026"}, {"deepgram", "nova-3-general"}, {"gemini", "gemini-2.5-flash"},
      {"meta", "muse-voice-transcribe-1.0"}, {"minimax", "asr-1.0"}, {"mistral", "voxtral-mini-latest"},
      {"openai", "gpt-4o-transcribe-diarize"}, {"openai", "whisper-1"},
      {"openrouter", "openai/gpt-4o-mini-transcribe"}, {"xai", "grok-stt"},
    }.each do |(provider, model)|
      it "#{provider}/#{model} can transcribe" do
        slug = model.gsub('.', '_').gsub('/', '_')
        replay("#{provider}_#{slug}_can_transcribe_with_language_hint", provider) do |context|
          transcription = context.transcribe(AUDIO, model: model, provider: provider, language: "en",
            assume_model_exists: provider == "minimax")

          transcription.text.should match(/ruby/i)
          transcription.model.should eq(model)
        end
      end
    end

    it "vertexai/gemini-2.5-flash can transcribe" do
      StubServer.run do |stubs|
        CrystalLLM::Provider.register(:vertexai, CrystalLLM::Providers::VertexAI)
        LiveCassette.stubs(
          "transcription_basic_functionality_vertexai_gemini-2_5-flash_can_transcribe_with_language_hint", stubs,
          {"<GOOGLE_CLOUD_PROJECT>" => "test-project", "<GOOGLE_CLOUD_LOCATION>" => "us-central1"})
        context = CrystalLLM::Context.new(VertexSpec.config(stubs.base))

        transcription = context.transcribe(AUDIO, model: "gemini-2.5-flash", provider: :vertexai, language: "en")

        transcription.text.should match(/ruby/i)
        transcription.model.should eq("gemini-2.5-flash")
      end
    end

    it "openai/gpt-transcribe sends it as languages" do
      replay("openai_gpt-transcribe_sends_a_language_hint_as_languages", "openai") do |context, requests|
        transcription = context.transcribe(AUDIO, model: "gpt-transcribe", provider: :openai, language: "en")

        transcription.text.should match(/ruby/i)
        transcription.model.should eq("gpt-transcribe")
        field(requests.first, "languages[]").should eq("en")
        field(requests.first, "language").should be_nil
      end
    end
  end

  it "xai/grok-stt labels words with speakers when speaker names are given" do
    replay("xai_grok-stt_labels_words_with_speakers_when_speaker_names_are_given", "xai") do |context|
      transcription = context.transcribe(AUDIO, model: "grok-stt", provider: :xai, speaker_names: [] of String)

      transcription.text.should match(/ruby/i)
      transcription.words.not_nil!.first.to_h.has_key?("speaker").should be_true
    end
  end

  it "mistral/voxtral-mini-latest labels segments with speakers when speaker names are given" do
    name = "mistral_voxtral-mini-latest_labels_segments_with_speakers_when_speaker_names_are_given"
    replay(name, "mistral") do |context|
      transcription = context.transcribe(AUDIO, model: "voxtral-mini-latest", provider: :mistral,
        speaker_names: [] of String)

      transcription.text.should match(/ruby/i)
      transcription.segments.not_nil!.first.to_h.has_key?("speaker_id").should be_true
    end
  end

  it "openai/gpt-4o-transcribe streams text deltas and returns the final transcription" do
    name = "openai_gpt-4o-transcribe_streams_text_deltas_and_returns_the_final_transcription"
    replay(name, "openai") do |context|
      chunks = [] of CrystalLLM::TranscriptionChunk
      transcription = context.transcribe(AUDIO, model: "gpt-4o-transcribe", provider: :openai) { |chunk| chunks << chunk }

      chunks.compact_map(&.delta).join.should match(/ruby/i)
      chunks.last.done?.should be_true
      transcription.text.should match(/ruby/i)
      transcription.model.should eq("gpt-4o-transcribe")
    end
  end

  it "openai/gpt-4o-transcribe-diarize streams segments labelled with speakers" do
    replay("openai_gpt-4o-transcribe-diarize_streams_segments_labelled_with_speakers", "openai") do |context|
      chunks = [] of CrystalLLM::TranscriptionChunk
      transcription = context.transcribe(AUDIO, model: "gpt-4o-transcribe-diarize", provider: :openai) do |chunk|
        chunks << chunk
      end

      segments = chunks.select(&.segment?).compact_map(&.segment)
      segments.should_not be_empty
      segments.first.to_h.has_key?("speaker").should be_true
      transcription.text.should match(/ruby/i)
      transcription.segments.not_nil!.map(&.to_h).should eq(segments.map(&.to_h))
    end
  end

  it "streams Mistral transcriptions with speaker segments and usage" do
    replay("streams_mistral_transcriptions_with_speaker_segments_and_usage", "mistral") do |context|
      chunks = [] of CrystalLLM::TranscriptionChunk
      transcription = context.transcribe(AUDIO, model: "voxtral-mini-latest", provider: :mistral,
        speaker_names: [] of String) { |chunk| chunks << chunk }

      chunks.last.done?.should be_true
      transcription.text.should match(/ruby/i)
      transcription.segments.not_nil!.first.to_h.has_key?("speaker_id").should be_true
      transcription.tokens.audio_seconds.not_nil!.should be > 0
      transcription.duration.not_nil!.should be > 0
    end
  end

  it "meta/muse-voice-transcribe-1.0 labels turns with speakers when speaker names are given" do
    replay("meta_muse-voice-transcribe-1_0_labels_turns_with_speakers_when_speaker_names_are_given", "meta") do |context|
      transcription = context.transcribe(AUDIO, model: "muse-voice-transcribe-1.0", provider: :meta,
        speaker_names: [] of String)

      transcription.text.to_s.should_not be_empty
      turn = transcription.segments.not_nil!.first.to_h
      turn["speaker"].to_s.should_not be_empty
      turn["start"].to_s.to_f.should be >= 0
    end
  end

  it "meta/muse-voice-transcribe-1.0 streams turns labelled with speakers" do
    replay("meta_muse-voice-transcribe-1_0_streams_turns_labelled_with_speakers", "meta") do |context|
      chunks = [] of CrystalLLM::TranscriptionChunk
      transcription = context.transcribe(AUDIO, model: "muse-voice-transcribe-1.0", provider: :meta,
        speaker_names: [] of String) { |chunk| chunks << chunk }

      chunks.find!(&.segment?).segment.not_nil!.to_h["speaker"].to_s.should_not be_empty
      chunks.last.done?.should be_true
      transcription.text.to_s.should_not be_empty
      transcription.duration.not_nil!.should be > 0
    end
  end

  it "meta/muse-voice-transcribe-1.0 streams a transcript with no turns" do
    replay("meta_muse-voice-transcribe-1_0_streams_a_transcript_with_no_turns", "meta") do |context|
      chunks = [] of CrystalLLM::TranscriptionChunk
      transcription = context.transcribe(AUDIO, model: "muse-voice-transcribe-1.0", provider: :meta) do |chunk|
        chunks << chunk
      end

      chunks.compact_map(&.delta).join.should match(/ruby/i)
      chunks.last.done?.should be_true
      transcription.text.should match(/ruby/i)
    end
  end
end
