# ported from spec/ruby_llm/providers/mistral/transcription_spec.rb and the Mistral
# examples of protocol_render_transcription_options_spec.rb and
# rejected_options_spec.rb @ ruby_llm 2.3.0.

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

private def transcription_with(usage) : CrystalLLM::Transcription
  body = {model: MODEL.id, text: "Hello, Ruby.", language: "en", segments: [] of String, usage: usage}
  MistralSpec.chat_completions.parse_transcription_response(MistralSpec.response(body), model: MODEL.id)
end

describe CrystalLLM::Providers::Mistral::Transcription do
  it "counts the audio seconds Mistral bills and not the tokens it reports next to them" do
    transcription = transcription_with({prompt_audio_seconds: 120, prompt_tokens: 3, completion_tokens: 13,
                                        total_tokens: 3016})

    transcription.duration.should eq(120)
    transcription.tokens.input.should be_nil
    transcription.tokens.output.should be_nil
    transcription.tokens.audio_seconds.should eq(120)
  end

  it "prices a transcription with the price of a second of audio alone" do
    CrystalLLM.config.price(MODEL.id, provider: :mistral,
      audio_seconds: {standard: {input_per_million: 0.0035 / 60 * 1_000_000}})
    tokens = transcription_with({prompt_audio_seconds: 120, prompt_tokens: 3, completion_tokens: 13}).tokens

    CrystalLLM.models.find(MODEL.id, provider: :mistral).cost_for(tokens).total.not_nil!.should be_close(0.007, 1e-9)
  end

  it "keeps the token counts of a reply without billed audio seconds" do
    tokens = transcription_with({prompt_tokens: 3, completion_tokens: 13}).tokens

    tokens.input.should eq(3)
    tokens.output.should eq(13)
    tokens.audio_seconds.should be_nil
  end

  it "leaves audio seconds to the shared rule when Mistral reports none" do
    response = MistralSpec.response({text: "Hello.", duration: 2.5})

    MistralSpec.chat_completions.parse_transcription_response(response, model: MODEL.id)
      .tokens.audio_seconds.should eq(2.5)
  end

  it "raises when the stream ends before transcription.done" do
    MistralSpec.with_server(MistralSpec.events({type: "transcription.text.delta", text: "Hello"})) do |provider, _|
      chunks = [] of CrystalLLM::TranscriptionChunk

      expect_raises(CrystalLLM::ConnectionError, /ended before completion/) do
        provider.transcribe(audio, model: MODEL, language: nil) { |chunk| chunks << chunk }
      end
      chunks.map(&.delta).should eq(["Hello"])
    end
  end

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
    result.tokens.input.should be_nil
    result.tokens.output.should be_nil
    result.tokens.audio_seconds.should eq(3)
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
