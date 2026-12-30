# ported from spec/ruby_llm/protocols/chat_completions/transcription_spec.rb @ ruby_llm 2.3.0.

require "../../spec_helper"
require "../../support/openai_provider"

private alias Form = CrystalLLM::Transport::Multipart::Form
private alias FilePart = CrystalLLM::Transport::Multipart::FilePart

private def protocol : CrystalLLM::Protocols::ChatCompletions
  OpenAISpec.chat_completions
end

private def file_part : FilePart
  FilePart.new(IO::Memory.new("audio bytes"), "audio/wav", "clip.wav")
end

private def render(part : FilePart = file_part, **options) : Form
  protocol.render_transcription_payload(part, **options).as(Form)
end

private def parse(body : String) : CrystalLLM::Transcription
  protocol.parse_transcription_response(OpenAISpec.response(JSON.parse(body)), model: "whisper-1")
end

# A service that sends the final event OpenAI's own API does, so a local
# server can stand in for it.
private class FinalEventService < OpenAISpec::Compatible
  protocol :chat_completions, CrystalLLM::Protocols::ChatCompletions

  def transcription_done_event_required? : Bool
    true
  end
end

# Streams a transcription that a local server ends after *event*.
private def stream_from(kind : CrystalLLM::Provider.class, event,
                        &block : CrystalLLM::TranscriptionChunk ->) : CrystalLLM::Transcription
  result = nil
  reply = FakeLLM::Reply.new(body: "data: #{event.to_json}\n\n", content_type: "text/event-stream")
  OpenAISpec.with_base([reply]) do |base, _requests|
    config = OpenAISpec.config
    config.compatible_api_key = "test"
    config.compatible_api_base = "#{base}/v1"
    result = kind.new(config).transcribe(audio, model: OpenAISpec.model("gpt-4o-transcribe"),
      language: nil, &block)
  end
  result.not_nil!
end

private def audio : CrystalLLM::Attachment
  CrystalLLM::Attachment.new(IO::Memory.new("audio bytes"), filename: "clip.wav")
end

describe CrystalLLM::Protocols::ChatCompletions::Transcription do
  describe "stream completion" do
    %w[delta segment].each do |kind|
      it "rejects a hosted stream ending with a #{kind}" do
        event = {type: "transcript.text.#{kind}", delta: "half", text: "half"}
        chunks = [] of CrystalLLM::TranscriptionChunk

        error = expect_raises(CrystalLLM::ConnectionError, /ended before completion/) do
          stream_from(FinalEventService, event) { |chunk| chunks << chunk }
        end

        error.response.not_nil!.status.should eq(200)
        chunks.map(&.raw).should eq([JSON.parse(event.to_json)])
      end
    end

    it "keeps delta-only streams on compatible endpoints" do
      stream_from(OpenAISpec::Compatible, {type: "transcript.text.delta", delta: "all"}) { }
        .text.should eq("all")
    end

    it "requires the final event on OpenAI's own API only" do
      OpenAISpec.provider.transcription_done_event_required?.should be_true
      OpenAISpec.provider(OpenAISpec.config("https://transcription.example/v1"))
        .transcription_done_event_required?.should be_false
      OpenAISpec.compatible.transcription_done_event_required?.should be_false
    end
  end

  describe "#render_transcription_payload" do
    it "defaults diarize models to diarized_json and chooses no chunking strategy" do
      part = file_part
      payload = render(part, model: "gpt-4o-transcribe-diarize", language: nil)

      payload.keys.should eq(%w[model file response_format])
      payload["model"].should eq("gpt-4o-transcribe-diarize")
      payload["file"].as(FilePart).should be(part)
      payload["response_format"].should eq("diarized_json")
    end

    it "keeps the format the caller asked for on a diarize model" do
      render(model: "gpt-4o-transcribe-diarize", language: nil, format: "json")["response_format"].should eq("json")
    end

    it "sets no defaults for other models" do
      payload = render(model: "whisper-1", language: "en")

      payload.keys.should eq(%w[model file language])
      payload["language"].should eq("en")
    end

    it "sends a language hint to gpt-transcribe as languages" do
      %w[gpt-transcribe gpt-transcribe-2026-07-28].each do |id|
        payload = render(model: id, language: "es")

        payload.keys.should eq(%w[model file languages])
        payload["languages"].should eq(["es"])
      end
    end

    it "sends candidate languages to a gpt-transcribe snapshot as languages" do
      payload = render(model: "gpt-transcribe-2026-07-28", language: %w[en fr])

      payload.keys.should eq(%w[model file languages])
      payload["languages"].should eq(%w[en fr])
    end

    it "keeps language for a deployment named after gpt-transcribe" do
      payload = render(model: "gpt-transcribe-production", language: "es")

      payload.keys.should eq(%w[model file language])
      payload["language"].should eq("es")
    end

    it "sends no language field to gpt-transcribe without a hint" do
      render(model: "gpt-transcribe", language: nil).keys.should eq(%w[model file])
    end

    it "maps format to response_format" do
      render(model: "whisper-1", language: nil, format: "verbose_json")["response_format"].should eq("verbose_json")
    end

    it "sends the prompt and the temperature" do
      payload = render(model: "whisper-1", language: nil, prompt: "Names: Ada", temperature: 0.2)

      payload["prompt"].should eq("Names: Ada")
      payload["temperature"].should eq(0.2)
    end

    it "maps speaker names and references to the known speaker fields" do
      payload = render(model: "gpt-4o-transcribe-diarize", language: nil, speaker_names: ["Alice"],
        speaker_references: [audio])

      payload["known_speaker_names"].should eq(["Alice"])
      payload["known_speaker_references"].as(Array).size.should eq(1)
    end

    it "encodes a speaker reference given as an attachment" do
      payload = render(model: "gpt-4o-transcribe-diarize", language: nil, speaker_names: ["Alice"],
        speaker_references: [audio])

      payload["known_speaker_references"].as(Array).first.as(String).should start_with("data:audio/wav;base64,")
    end

    it "merges provider options over rendered defaults" do
      payload = render(model: "gpt-4o-transcribe-diarize", language: nil,
        provider_options: JSON.parse(%({"chunking_strategy": {"type": "server_vad"}, "response_format": "json"})).as_h)

      payload["chunking_strategy"].should eq({"type" => "server_vad"})
      payload["response_format"].should eq("json")
    end
  end

  describe "#render_transcription_options" do
    it "asks for a verbose response with the granularities named" do
      protocol.render_transcription_options(timestamps: :word)
        .should eq(JSON.parse(%({"response_format": "verbose_json", "timestamp_granularities": ["word"]})).as_h)
      protocol.render_transcription_options(timestamps: %i[word segment], format: nil, streaming: false)
        .should eq(JSON.parse(
          %({"response_format": "verbose_json", "timestamp_granularities": ["word", "segment"]})).as_h)
      protocol.render_transcription_options(timestamps: "segment", format: "verbose_json")
        .should eq(JSON.parse(%({"response_format": "verbose_json", "timestamp_granularities": ["segment"]})).as_h)
    end

    it "takes no options without timestamps" do
      protocol.render_transcription_options(timestamps: nil, format: "json", streaming: true).should be_empty
    end

    it "rejects the granularities, formats, and streams it cannot serve" do
      expect_raises(ArgumentError, "Transcription timestamps must be word or segment") do
        protocol.render_transcription_options(timestamps: :character, format: nil, streaming: false)
      end
      expect_raises(ArgumentError, "Transcription timestamps must be word or segment") do
        protocol.render_transcription_options(timestamps: [] of String)
      end
      expect_raises(ArgumentError, "Transcription timestamps require a non-streaming verbose_json response") do
        protocol.render_transcription_options(timestamps: :word, format: "json")
      end
      expect_raises(ArgumentError, "Transcription timestamps require a non-streaming verbose_json response") do
        protocol.render_transcription_options(timestamps: :word, streaming: true)
      end
    end
  end

  describe "#parse_transcription_response" do
    it "preserves word-level timestamp data from verbose transcription responses" do
      words = %([{"word": "Hello", "start": 0.0, "end": 0.5}, {"word": "world", "start": 0.6, "end": 1.0}])
      segments = %([{"id": 0, "text": "Hello world", "start": 0.0, "end": 1.0}])

      transcription = parse(%({"text": "Hello world", "language": "english", "duration": 1.0,
        "segments": #{segments}, "words": #{words}, "usage": {"input_tokens": 12, "output_tokens": 3}}))

      transcription.text.should eq("Hello world")
      transcription.language.should eq("english")
      transcription.duration.should eq(1.0)
      transcription.words.not_nil!.map(&.to_h).should eq(JSON.parse(words).as_a.map(&.as_h))
      transcription.segments.not_nil!.map(&.to_h).should eq(JSON.parse(segments).as_a.map(&.as_h))
      transcription.tokens.input.should eq(12)
      transcription.tokens.output.should eq(3)
      transcription.tokens.audio_seconds.should be_nil
    end

    it "counts the audio seconds a duration-billed model reports" do
      transcription = parse(%({"text": "Hello", "usage": {"type": "duration", "seconds": 9}}))

      transcription.tokens.audio_seconds.should eq(9)
      transcription.tokens.input.should be_nil
      transcription.duration.should eq(9)
    end

    it "counts the reported duration when the provider reports no token usage" do
      parse(%({"text": "Hello", "duration": 8.47})).tokens.audio_seconds.should eq(8.47)
    end

    it "reads a plain text response" do
      transcription = protocol.parse_transcription_response(OpenAISpec.response("Hello world"), model: "whisper-1")

      transcription.text.should eq("Hello world")
      transcription.model.should eq("whisper-1")
    end
  end

  describe "#transcribe" do
    it "uploads the audio as a multipart form" do
      OpenAISpec.with_server(FakeLLM.json(%({"text": "Hello world"}))) do |provider, requests|
        transcription = provider.transcribe(audio, model: OpenAISpec.model("whisper-1"), language: "en")

        transcription.text.should eq("Hello world")
        request = requests.first
        request.resource.should eq("/v1/audio/transcriptions")
        request.headers["Content-Type"].should start_with("multipart/form-data")
        request.body.should contain(%(name="file"; filename="clip.wav"))
        request.body.should contain("audio bytes")
        request.body.should contain(%(name="language"))
      end
    end

    it "asks for word timestamps through the verbose format" do
      OpenAISpec.with_server(FakeLLM.json(%({"text": "Hello world"}))) do |provider, requests|
        provider.transcribe(audio, model: OpenAISpec.model("whisper-1"), language: nil, timestamps: :word)

        requests.first.body.should contain("verbose_json")
        requests.first.body.should contain(%(name="timestamp_granularities[]"))
      end
    end

    it "streams deltas and builds the transcription from the final event" do
      reply = FakeLLM.stream(
        {type: "transcript.text.delta", delta: "Hello"},
        {type: "transcript.text.delta", delta: " world"},
        {type: "transcript.text.done", text: "Hello world", usage: {input_tokens: 12, output_tokens: 3}},
        done: false)

      OpenAISpec.with_server(reply) do |provider, requests|
        chunks = [] of CrystalLLM::TranscriptionChunk
        transcription = provider.transcribe(audio, model: OpenAISpec.model("gpt-4o-transcribe"),
          language: nil) { |chunk| chunks << chunk }

        chunks.map(&.type).should eq(%w[delta delta done])
        chunks.compact_map(&.delta).join.should eq("Hello world")
        chunks.last.text.should eq("Hello world")
        transcription.text.should eq("Hello world")
        transcription.tokens.input.should eq(12)
        transcription.tokens.output.should eq(3)
        requests.first.body.should contain(%(name="stream"))
      end
    end

    it "rebuilds a diarized transcript from its streamed segments" do
      reply = FakeLLM.stream(
        {type: "transcript.text.segment", id: "seg_1", text: "Hello", speaker: "A", start: 0.0, end: 0.5},
        {type: "transcript.text.segment", id: "seg_2", text: "world", speaker: "B", start: 0.6, end: 1.0},
        {type: "unknown.event"},
        done: false)

      OpenAISpec.with_server(reply) do |provider, _requests|
        chunks = [] of CrystalLLM::TranscriptionChunk
        transcription = provider.transcribe(audio, model: OpenAISpec.model("gpt-4o-transcribe-diarize"),
          language: nil) { |chunk| chunks << chunk }

        chunks.map(&.type).should eq(["segment", "segment", nil])
        chunks.first.segment.not_nil!.key?("type").should be_false
        transcription.text.should eq("Hello world")
        transcription.segments.not_nil!.map(&.speaker).should eq(%w[A B])
      end
    end
  end
end
