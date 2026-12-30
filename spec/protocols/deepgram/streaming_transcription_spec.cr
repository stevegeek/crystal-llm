# ported from spec/ruby_llm/protocols/deepgram/streaming_transcription_spec.rb @ ruby_llm 2.3.0,
# and the streaming example of
# spec/ruby_llm/providers/deepgram_spec.rb against a local WebSocket server.

require "../deepgram_helper"

private def protocol(provider = DeepgramSpec.provider)
  DeepgramSpec.protocol(provider)
end

private RESULT = <<-JSON
  {"type": "Results", "start": 1.2, "duration": 0.8, "channel_index": [0, 1],
   "channel": {"alternatives": [{"transcript": "Hello Ruby.", "words": [{"word": "hello", "speaker": 0}]}]}}
  JSON

private def final(text : String, start : Float64) : String
  {type: "Results", is_final: true, start: start, duration: 0.5,
   channel: {alternatives: [{transcript: text, words: [{word: text.downcase}]}]}}.to_json
end

# Answers the audio with *events* once the stream is closed, then hangs up.
private def answering(*events : String) : Proc(HTTP::WebSocket, String, AudioSpec::Session, Nil)
  ->(socket : HTTP::WebSocket, message : String, _session : AudioSpec::Session) do
    if JSON.parse(message)["type"] == "CloseStream"
      events.each { |event| socket.send(event) }
      socket.close(HTTP::WebSocket::CloseCode::NormalClosure)
    end
    nil
  end
end

# Streams a transcription the server answers with *events*, and returns the
# error it raises.
private def stream_error(*events : String, redact : Bool = false) : CrystalLLM::Error
  error = nil
  AudioSpec.with_websocket(answering(*events)) do |base, _session|
    config = DeepgramSpec.config(base)
    config.redact_error_messages = redact
    error = expect_raises(CrystalLLM::Error) do
      DeepgramSpec.provider(config).transcribe(AudioSpec.attachment, model: DeepgramSpec.model("nova-3-general"),
        language: nil) { }
    end
  end
  error.not_nil!
end

describe CrystalLLM::Protocols::Deepgram::StreamingTranscription do
  it "separates revisable partials from timed committed segments and word speakers" do
    event = JSON.parse(RESULT)
    segments = [] of CrystalLLM::Protocol::Payload
    chunks = [] of CrystalLLM::TranscriptionChunk
    protocol.process_transcription_result(event, segments) { |chunk| chunks << chunk }
    segments.should be_empty

    committed = JSON::Any.new(event.as_h.merge({"is_final" => JSON::Any.new(true)}))
    protocol.process_transcription_result(committed, segments) { |chunk| chunks << chunk }

    chunks.first.partial?.should be_true
    chunks.first.text.should eq("Hello Ruby.")
    chunks.first.delta.should be_nil
    chunks.last.segment?.should be_true
    chunks.last.delta.should eq("Hello Ruby.")
    segments.first["start"].should eq(1.2)
    segments.first["end"].should eq(2.0)
    segments.first["channel"].should eq(0)
    segments.first["words"][0]["speaker"].should eq(0)
  end

  it "leaves out a result without a transcript, and what a committed one does not report" do
    segments = [] of CrystalLLM::Protocol::Payload
    chunks = [] of CrystalLLM::TranscriptionChunk
    empty = JSON.parse(%({"type": "Results", "is_final": true, "channel": {"alternatives": [{"transcript": ""}]}}))
    bare = JSON.parse(%({"type": "Results", "is_final": true, "channel": {"alternatives": [{"transcript": "Hi"}]}}))

    protocol.process_transcription_result(empty, segments) { |chunk| chunks << chunk }
    protocol.process_transcription_result(bare, segments) { |chunk| chunks << chunk }
    protocol.process_transcription_result(bare, segments) { |chunk| chunks << chunk }

    chunks.map(&.delta).should eq(["Hi", " Hi"])
    segments.first.should eq(AudioSpec.options(%({"text": "Hi", "end": 0.0})))
  end

  it "counts the seconds it is billed by" do
    result = protocol.build_live_transcription([AudioSpec.options(%({"text": "Hello."}))],
      JSON.parse(%({"duration": 3.7})), model: "nova-3-general", language: nil)

    result.duration.should eq(3.7)
    result.tokens.audio_seconds.should eq(3.7)
  end

  it "builds the URL of the live endpoint from the API base" do
    url = protocol(DeepgramSpec.provider(DeepgramSpec.config("https://deepgram.example.com/")))
      .streaming_transcription_url(model: "nova-3-general", language: nil, speaker_names: nil,
        provider_options: CrystalLLM::Protocol::Payload.new, prompt: nil)
    default = protocol.streaming_transcription_url(model: "nova-3-general", language: "en", speaker_names: %w[A],
      provider_options: AudioSpec.options(%({"keyterm": ["Ruby", "Crystal"], "interim_results": false})),
      prompt: "ignored")

    url.should eq("wss://deepgram.example.com/v1/listen?model=nova-3-general&smart_format=true&interim_results=true")
    default.should eq("wss://api.deepgram.com/v1/listen?model=nova-3-general&language=en&smart_format=true" \
                      "&interim_results=false&diarize_model=latest&keyterm=Ruby&keyterm=Crystal")
  end

  it "sends all audio bytes before requesting the final transcript and connection close" do
    audio = "a" * 20_000
    seen_before_close = 0
    on_text = ->(socket : HTTP::WebSocket, _message : String, session : AudioSpec::Session) do
      seen_before_close = session.binary.size
      socket.send(%({"type": "Metadata", "duration": 1.0}))
      socket.close(HTTP::WebSocket::CloseCode::NormalClosure)
      nil
    end

    AudioSpec.with_websocket(on_text) do |base, session|
      provider = DeepgramSpec.provider(DeepgramSpec.config(base))
      provider.transcribe(AudioSpec.attachment(audio.to_slice), model: DeepgramSpec.model("nova-3-general"),
        language: nil) { }

      session.binary.to_s.should eq(audio)
      seen_before_close.should eq(20_000)
      session.texts.should eq([%({"type":"CloseStream"})])
    end
  end

  it "routes streaming transcription through the authenticated WebSocket endpoint" do
    AudioSpec.with_websocket(answering(%({"type": "Metadata", "duration": 3.7}))) do |base, session|
      chunks = [] of CrystalLLM::TranscriptionChunk
      provider = DeepgramSpec.provider(DeepgramSpec.config(base))

      result = provider.transcribe(AudioSpec.attachment, model: DeepgramSpec.model("nova-3-general"),
        language: nil) { |chunk| chunks << chunk }

      session.resources.should eq(["/v1/listen?model=nova-3-general&smart_format=true&interim_results=true"])
      session.headers.first["Authorization"].should eq("Token deepgram-key")
      result.duration.should eq(3.7)
      result.text.should eq("")
      chunks.map(&.type).should eq([CrystalLLM::TranscriptionChunk::DONE])
    end
  end

  it "streams partials and segments, then the whole transcript with its usage" do
    events = {RESULT, final("Hello", 0.0), final("Ruby.", 0.5), %({"type": "Metadata", "duration": 1.0})}
    AudioSpec.with_websocket(answering(*events)) do |base, _session|
      chunks = [] of CrystalLLM::TranscriptionChunk
      provider = DeepgramSpec.provider(DeepgramSpec.config(base))

      result = provider.transcribe(AudioSpec.attachment, model: DeepgramSpec.model("nova-3-general"),
        language: "en", prompt: "Ruby") { |chunk| chunks << chunk }

      chunks.map(&.type).should eq(%w[partial segment segment done])
      chunks.compact_map(&.delta).should eq(["Hello", " Ruby."])
      chunks.last.text.should eq("Hello Ruby.")
      result.text.should eq("Hello Ruby.")
      result.language.should eq("en")
      result.model.should eq("nova-3-general")
      result.segments.not_nil!.map(&.end).should eq([0.5, 1.0])
      result.words.not_nil!.map(&.fetch("word").as_s).should eq(%w[hello ruby.])
      result.crystal_llm_usage_entries.map(&.status).should eq(%w[succeeded])
    end
  end

  describe "provider error events" do
    it "redacts provider error text while keeping provider_message and provider" do
      error = stream_error(%({"type": "UtteranceEnd"}),
        %({"type": "Error", "description": "Secret account or audio detail"}), redact: true)

      error.class.should eq(CrystalLLM::Error)
      error.message.should eq("deepgram returned an error")
      error.provider.should eq("deepgram")
      error.provider_message.should eq("Secret account or audio detail")
    end

    it "surfaces provider error text when redaction is disabled" do
      error = stream_error(%({"type": "Error", "message": "Invalid audio"}))

      error.class.should eq(CrystalLLM::Error)
      error.message.should eq("Invalid audio")
      error.provider.should eq("deepgram")
      error.provider_message.should eq("Invalid audio")
    end

    it "uses the fallback message when the error event has no text" do
      error = stream_error(%({"type": "Error"}), redact: true)

      error.class.should eq(CrystalLLM::Error)
      error.message.should eq("Deepgram transcription failed")
      error.provider.should eq("deepgram")
      error.provider_message.should be_nil
    end

    it "raises ConnectionError when the socket closes before the completion metadata" do
      error = stream_error(final("Hello", 0.0))

      error.should be_a(CrystalLLM::ConnectionError)
      error.message.should eq("Deepgram transcription ended before its completion metadata")
    end
  end
end
