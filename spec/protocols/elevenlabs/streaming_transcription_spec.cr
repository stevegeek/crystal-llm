# ported from spec/ruby_llm/protocols/elevenlabs/streaming_transcription_spec.rb @ ruby_llm 2.3.0,
# against a local WebSocket server.

require "base64"
require "../elevenlabs_helper"

private def protocol
  ElevenLabsSpec.protocol
end

private def committed(text : String, start : Int32 = 0) : Array(String)
  [{message_type: "committed_transcript", text: text}.to_json,
   {message_type: "committed_transcript_with_timestamps", text: text, language_code: "en",
    words: [{text: text, start: start, end: start + 1}]}.to_json]
end

# *seconds* of 8 kHz mu-law WAV audio.
private def mulaw(seconds : Float64) : CrystalLLM::Transcription::WavAudio
  CrystalLLM::Transcription::WavAudio.new(AudioSpec.wav(seconds, sample_rate: 8000, bits_per_sample: 8, encoding: 7))
end

private def form(json : String) : CrystalLLM::Transport::Multipart::Form
  form = CrystalLLM::Transport::Multipart::Form.new
  JSON.parse(json).as_h.each { |name, value| form[name] = CrystalLLM::Transport::Multipart.from_json(value) }
  form
end

# Answers the nth committed audio chunk with the nth group of events.
private def answering(groups : Array(Array(String))) : Proc(HTTP::WebSocket, String, AudioSpec::Session, Nil)
  commits = 0
  ->(socket : HTTP::WebSocket, message : String, _session : AudioSpec::Session) do
    if JSON.parse(message)["commit"] == true
      groups[commits]?.try(&.each { |event| socket.send(event) })
      commits += 1
      socket.close(HTTP::WebSocket::CloseCode::NormalClosure) if commits >= groups.size && groups.size < 2
    end
    nil
  end
end

# A socket that keeps the frames it is sent.
private class FrameRecorder
  getter frames = [] of JSON::Any

  def send_text(text : String) : Nil
    @frames << JSON.parse(text)
  end

  def sizes : Array(Int32)
    @frames.map { |frame| Base64.decode(frame["audio_base_64"].as_s).size }
  end

  def audio : Bytes
    io = IO::Memory.new
    @frames.each { |frame| io.write(Base64.decode(frame["audio_base_64"].as_s)) }
    io.to_slice
  end
end

# Acknowledgements that check every commit was sent before them.
private class Acknowledgements
  getter commit_sizes = [] of Int32

  def initialize(@socket : FrameRecorder)
  end

  def receive? : Bool?
    @socket.frames.last["commit"].should eq(true)
    @commit_sizes << @socket.sizes.sum
    true
  end
end

describe CrystalLLM::Protocols::ElevenLabs::StreamingTranscription do
  it "appends committed groups and retains their word timestamps" do
    audio = mulaw(25.0)
    AudioSpec.with_websocket(answering([committed("First sentence."), committed("Second sentence.", start: 20)])) do |base, session|
      chunks = [] of CrystalLLM::TranscriptionChunk
      transcripts = protocol.collect_transcription(base.sub("http", "ws"), audio, 2) { |chunk| chunks << chunk }
      result = protocol.build_streaming_transcription(transcripts, audio, model: "scribe_v2_realtime")

      chunks.compact_map(&.delta).join.should eq("First sentence. Second sentence.")
      result.text.should eq("First sentence. Second sentence.")
      result.words.not_nil!.map(&.start).should eq([0.0, 20.0])
      result.language.should eq("en")
      result.duration.should eq(25.0)
      result.tokens.audio_seconds.should eq(25.0)
      session.texts.count { |text| JSON.parse(text)["commit"] == true }.should eq(2)
    end

    texts = %w[one two].insert(1, "").map { |text| JSON.parse({text: text}.to_json) }
    protocol.build_streaming_transcription(texts, audio, model: nil).text.should eq("one two")
    empty = JSON.parse(%({"message_type": "committed_transcript", "text": ""}))
    yielded = false
    protocol.process_transcription_event(empty, prefix: true) { yielded = true }
    yielded.should be_false
  end

  it "opens the socket with the request headers under the provider headers" do
    AudioSpec.with_websocket(answering([committed("Hi.")])) do |base, session|
      config = ElevenLabsSpec.config(base)
      config.request_headers = {"X-Gateway-Key" => "gw-secret", "xi-api-key" => "gateway"}

      ElevenLabsSpec.protocol(ElevenLabsSpec.provider(config))
        .collect_transcription(base.sub("http", "ws"), mulaw(1.0), 1) { }

      session.headers.first["X-Gateway-Key"].should eq("gw-secret")
      session.headers.first["xi-api-key"].should eq("elevenlabs-key")
    end
  end

  it "does not turn a truncated set of committed groups into a successful result" do
    AudioSpec.with_websocket(answering([[committed("First sentence.").last]])) do |base, _session|
      expect_raises(CrystalLLM::ConnectionError, /before its committed transcript/) do
        protocol.collect_transcription(base.sub("http", "ws"), mulaw(20.0), 2) { }
      end
    end
  end

  it "commits an exact twenty-second input once without dropping or duplicating audio" do
    audio = mulaw(20.0)
    socket = FrameRecorder.new
    commits = Channel(Bool).new(1)
    commits.send(true)

    protocol.send_transcription_audio(socket, audio, commits)

    socket.audio.should eq(audio.data)
    socket.frames.count { |frame| frame["commit"] == true }.should eq(1)
    socket.frames.last["commit"].should eq(true)
    socket.frames.first["message_type"].should eq("input_audio_chunk")
    socket.frames.first["sample_rate"].should eq(8000)
  end

  it "waits for every commit acknowledgement before sending the next group" do
    audio = mulaw(25.0)
    socket = FrameRecorder.new
    acknowledgements = Acknowledgements.new(socket)

    protocol.send_transcription_audio(socket, audio, acknowledgements)

    socket.frames.count { |frame| frame["commit"] == true }.should eq(2)
    acknowledgements.commit_sizes.should eq([160_000, 200_000])
    socket.audio.should eq(audio.data)
  end

  it "stops sending once the connection has closed" do
    socket = FrameRecorder.new
    commits = Channel(Bool).new
    commits.close

    protocol.send_transcription_audio(socket, mulaw(25.0), commits)

    socket.sizes.sum.should eq(160_000)
  end

  it "keeps tentative text separate from committed deltas" do
    chunks = [] of CrystalLLM::TranscriptionChunk
    event = JSON.parse(%({"message_type": "partial_transcript", "text": "Ruby"}))
    protocol.process_transcription_event(event) { |chunk| chunks << chunk }

    chunks.first.partial?.should be_true
    chunks.first.text.should eq("Ruby")
    chunks.first.delta.should be_nil
  end

  it "rejects endpoint modes that cannot produce the requested file transcript" do
    [%({"diarize": true}), %({"commit_strategy": "vad"}), %({"include_timestamps": false}),
     %({"filter_background_audio": true})].each do |options|
      expect_raises(ArgumentError) { protocol.validate_streaming_transcription(form(options)) }
    end
    protocol.validate_streaming_transcription(form(%({"commit_strategy": "manual", "include_timestamps": true})))
  end

  it "reports provider errors before returning a transcript" do
    event = JSON.parse(%({"message_type": "quota_exceeded", "error": "Quota exceeded"}))
    error = expect_raises(CrystalLLM::Error) { protocol.process_transcription_event(event) { } }
    error.message.should eq("Quota exceeded")
    error.provider.should eq("elevenlabs")
    error.provider_message.should eq("Quota exceeded")
  end

  it "redacts provider error text when redact_error_messages is enabled" do
    config = ElevenLabsSpec.config
    config.redact_error_messages = true
    redacting = ElevenLabsSpec.protocol(ElevenLabsSpec.provider(config))
    event = JSON.parse(%({"message_type": "quota_exceeded", "error": "Secret account or audio detail"}))

    error = expect_raises(CrystalLLM::Error) { redacting.process_transcription_event(event) { } }
    error.message.should eq("elevenlabs returned an error")
    error.provider.should eq("elevenlabs")
    error.provider_message.should eq("Secret account or audio detail")
  end

  it "ignores non-error control events" do
    protocol.process_transcription_event(JSON.parse(%({"message_type": "session_started"}))) { }.should be_nil
  end

  it "leaves the PCM sample rate to ElevenLabs" do
    audio = CrystalLLM::Transcription::WavAudio.new(AudioSpec.wav(0.1, sample_rate: 32_000))

    protocol.streaming_audio_format(audio).should eq("pcm_32000")
    protocol.streaming_audio_format(mulaw(0.1)).should eq("ulaw_8000")
  end

  it "rejects unsupported WAV encodings and channel layouts" do
    audio = CrystalLLM::Transcription::WavAudio.new(AudioSpec.wav(0.1, channels: 2))

    expect_raises(ArgumentError, /mono 16-bit PCM WAV/) { protocol.streaming_audio_format(audio) }
  end

  it "streams a file through the authenticated realtime endpoint" do
    AudioSpec.with_websocket(answering([committed("Hello Ruby.")])) do |base, session|
      chunks = [] of CrystalLLM::TranscriptionChunk
      provider = ElevenLabsSpec.provider(ElevenLabsSpec.config(base))

      result = provider.transcribe(AudioSpec.attachment, model: CrystalLLM::Model.default("scribe_v2_realtime",
        "elevenlabs"), language: "en") { |chunk| chunks << chunk }

      session.resources.should eq(["/v1/speech-to-text/realtime?model_id=scribe_v2_realtime&language_code=en" \
                                   "&audio_format=pcm_16000&commit_strategy=manual&include_timestamps=true" \
                                   "&include_language_detection=true"])
      session.headers.first["xi-api-key"].should eq("elevenlabs-key")
      chunks.map(&.type).should eq(%w[delta done])
      result.text.should eq("Hello Ruby.")
      result.duration.should eq(0.5)
      result.crystal_llm_usage_entries.map(&.status).should eq(%w[succeeded])
    end
  end

  it "refuses empty audio" do
    empty = AudioSpec.attachment(AudioSpec.wav(0.0))
    expect_raises(ArgumentError, "Streaming transcription requires non-empty audio") do
      ElevenLabsSpec.provider.transcribe(empty, model: CrystalLLM::Model.default("scribe_v2_realtime", "elevenlabs"),
        language: nil) { }
    end
  end
end
