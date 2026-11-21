# ported from spec/ruby_llm/providers/mistral/transcription_spec.rb and the Mistral
# examples of protocol_render_transcription_options_spec.rb and
# rejected_options_spec.rb @ ruby_llm 2.2.3.

require "../../spec_helper"
require "../../support/mistral_provider"

private MODEL = MistralSpec.model("voxtral-mini-latest")

private def audio : CrystalLLM::Attachment
  CrystalLLM::Attachment.new(IO::Memory.new("RIFF....WAVEfmt "), filename: "speech.wav")
end

private def transcribe_events(*events) : {CrystalLLM::Transcription, Array(CrystalLLM::TranscriptionChunk), TransportSpec::Request}
  result = nil
  chunks = [] of CrystalLLM::TranscriptionChunk
  request = nil
  MistralSpec.with_server(MistralSpec.events(*events)) do |provider, requests|
    result = provider.transcribe(audio, model: MODEL, language: nil) { |chunk| chunks << chunk }
    request = requests.first
  end
  {result.not_nil!, chunks, request.not_nil!}
end

describe CrystalLLM::Providers::Mistral::Transcription do
  it "streams Mistral text and preserves the final language, audio duration, and usage" do
    done = {type: "transcription.done", text: "Hello, Ruby.", language: "en",
            usage: {prompt_tokens: 8, completion_tokens: 4, prompt_audio_seconds: 3}}

    result, chunks, request = transcribe_events(
      {type: "transcription.language", audio_language: "en"},
      {type: "transcription.text.delta", text: "Hello, "},
      {type: "transcription.text.delta", text: "Ruby."},
      done
    )

    chunks.compact_map(&.delta).join.should eq("Hello, Ruby.")
    chunks.last.done?.should be_true
    chunks.last.raw.should eq(MistralSpec.json(done))
    chunks.first.type.should be_nil
    result.text.should eq("Hello, Ruby.")
    result.language.should eq("en")
    result.duration.should eq(3)
    result.tokens.input.should eq(8)
    result.tokens.output.should eq(4)
    request.resource.should eq("/v1/audio/transcriptions")
    request.body.should contain(%(name="stream"))
    request.body.should contain(%(name="model"))
    request.body.should contain("voxtral-mini-latest")
  end

  it "streams diarized segments without duplicating the final segments" do
    segment = {text: "Hello.", start: 0.0, end: 1.0, speaker_id: "speaker_0"}

    result, chunks, _ = transcribe_events(
      segment.merge({type: "transcription.segment"}),
      {type: "transcription.done", text: "Hello.", segments: [segment], usage: {} of String => String}
    )

    chunks.first.segment?.should be_true
    chunks.first.segment.not_nil!.to_h.should eq(MistralSpec.json(segment).as_h)
    result.segments.not_nil!.map(&.to_h).should eq([MistralSpec.json(segment).as_h])
  end

  it "preserves segments reported only by the final event" do
    segment = {text: "Hello.", start: 0.0, end: 1.0}

    result, _, _ = transcribe_events(
      {type: "transcription.done", text: "Hello.", segments: [segment], usage: {} of String => String})

    result.segments.not_nil!.map(&.to_h).should eq([MistralSpec.json(segment).as_h])
  end

  describe "#render_transcription_payload" do
    it "turns speaker names into diarization and a prompt into context bias" do
      part = CrystalLLM::Transport::Multipart::FilePart.new(IO::Memory.new("audio"), "audio/wav", "speech.wav")

      form = MistralSpec.chat_completions.render_transcription_payload(part, model: "voxtral-mini-latest",
        language: "en", speaker_names: %w[Ada Grace], prompt: "Ruby", temperature: 0.2,
        provider_options: CrystalLLM::Support::JSONValue.object(context_bias: %w[Ruby Crystal]))
        .as(CrystalLLM::Transport::Multipart::Form)

      form.keys.should eq(%w[model file language temperature context_bias diarize timestamp_granularities])
      form["model"].should eq("voxtral-mini-latest")
      form["file"].as(CrystalLLM::Transport::Multipart::FilePart).should be(part)
      form["language"].should eq("en")
      form["temperature"].should eq(0.2)
      form["diarize"].should eq(true)
      form["timestamp_granularities"].should eq(["segment"])
      form["context_bias"].should eq(%w[Ruby Crystal])
    end

    it "sends only what was asked for" do
      part = CrystalLLM::Transport::Multipart::FilePart.new(IO::Memory.new("audio"), "audio/wav", "speech.wav")

      form = MistralSpec.chat_completions.render_transcription_payload(part, model: "voxtral-mini-latest",
        language: nil, prompt: "Ruby").as(CrystalLLM::Transport::Multipart::Form)

      form.keys.should eq(%w[model file context_bias])
      form["context_bias"].should eq(["Ruby"])
    end
  end

  describe "#render_transcription_options" do
    it "does not apply OpenAI response formats to Mistral timestamp requests" do
      protocol = MistralSpec.chat_completions

      protocol.render_transcription_options(timestamps: :segment, streaming: true)
        .should eq(CrystalLLM::Support::JSONValue.object(timestamp_granularities: ["segment"]))
      protocol.render_transcription_options(timestamps: "segment")
        .should eq(CrystalLLM::Support::JSONValue.object(timestamp_granularities: ["segment"]))
      protocol.render_transcription_options(timestamps: nil).should be_empty
      expect_raises(ArgumentError, /must be segment/) { protocol.render_transcription_options(timestamps: :word) }
      expect_raises(ArgumentError, /must be segment/) do
        protocol.render_transcription_options(timestamps: %w[segment])
      end
    end
  end

  describe "#rejected_options" do
    it "rejects the transcription options Mistral has no way to carry" do
      provider = MistralSpec.provider

      expect_raises(ArgumentError, /Mistral transcribe does not accept format/) do
        provider.transcribe(audio, model: MODEL, language: nil, format: "json")
      end
      expect_raises(ArgumentError, /Mistral transcribe does not accept speaker_references/) do
        provider.transcribe(audio, model: MODEL, language: nil, speaker_references: [audio])
      end
      MistralSpec.chat_completions.rejected_options("embed").should eq(%w[task_type title])
    end
  end

  describe "#transcribe" do
    it "reads a plain response, with the audio seconds Mistral bills" do
      reply = FakeLLM.json({text: "Hello.", language: "en", usage: {prompt_audio_seconds: 2, prompt_tokens: 5}})
      MistralSpec.with_server(reply) do |provider, requests|
        transcription = provider.transcribe(audio, model: MODEL, language: "en", timestamps: :segment)

        transcription.text.should eq("Hello.")
        transcription.duration.should eq(2)
        requests.first.body.should contain(%(name="timestamp_granularities))
        requests.first.body.should_not contain(%(name="stream"))
      end
    end
  end
end
