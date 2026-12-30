# ported from spec/ruby_llm/protocols/gemini/live_transcription_spec.rb @ ruby_llm 2.3.0.

# ruby_llm stubs the WebSocket connection. Here a local WebSocket server
# plays the Live API: it answers the setup message with the first scripted
# event and the end of the audio with the others. The audio is a WAV built
# in memory. The examples about the setup message, the opening request, and
# a connection that ends early are Crystal-only.
require "../../spec_helper"
require "../../support/gemini_provider"
require "../../../src/crystal_llm/providers/vertexai"

private MODEL = "gemini-3.5-transcribe-live"

private EVENTS = [
  %({"setupComplete":{}}),
  %({"serverContent":{"interimInputTranscription":{"text":"Hel"}}}),
  %({"serverContent":{"inputTranscription":{"text":"Hello."}},
     "usageMetadata":{"promptTokenCount":12,"candidatesTokenCount":2}}),
  %({"serverContent":{"generationComplete":true}}),
]

private TRAILING = %({"serverContent":{"turnComplete":true},
                      "usageMetadata":{"promptTokenCount":93,"candidatesTokenCount":10}})

# What the server saw.
private class LiveSpecServer
  getter frames = [] of JSON::Any
  getter openings = [] of HTTP::Request
  property frames_before_setup_complete : Int32? = nil
end

private def deliver(socket : HTTP::WebSocket, messages : Array(String), hang_up : Bool) : Nil
  messages.each { |message| socket.send(message) }
  socket.close if hang_up
rescue IO::Error
  nil
end

# Runs a WebSocket server that answers the setup message with the first of
# *replies*, after *setup_delay*, and the end of the audio with the others.
# With *hang_up* it closes once it has sent what it had to send. Yields what
# the server saw and the API base to configure.
private def with_live_server(replies : Array(String), *, hang_up : Bool = false,
                             setup_delay : Time::Span? = nil, & : LiveSpecServer, String ->) : Nil
  state = LiveSpecServer.new
  handler = HTTP::WebSocketHandler.new do |socket, context|
    state.openings << context.request
    socket.on_message do |message|
      frame = JSON.parse(message)
      state.frames << frame
      if frame["setup"]?
        first = replies.first(1)
        if delay = setup_delay
          spawn do
            sleep delay
            state.frames_before_setup_complete = state.frames.size
            deliver(socket, first, hang_up && replies.size <= 1)
          end
        else
          deliver(socket, first, hang_up && replies.size <= 1)
        end
      elsif frame.dig?("realtimeInput", "activityEnd")
        deliver(socket, replies.skip(1), hang_up)
      end
    end
  end
  server = HTTP::Server.new([handler])
  address = server.bind_tcp("127.0.0.1", 0)
  spawn { server.listen }
  Fiber.yield
  begin
    yield state, "http://127.0.0.1:#{address.port}/v1beta"
  ensure
    server.close
  end
end

# Registers the provider and points the global configuration at *api_base*.
private def configure_live(api_base : String? = nil) : CrystalLLM::Providers::Gemini
  CrystalLLM::Provider.register(:gemini, CrystalLLM::Providers::Gemini)
  config = CrystalLLM.config
  config.gemini_api_key = "test"
  config.gemini_api_base = api_base
  config.request_timeout = 5
  CrystalLLM::Providers::Gemini.new(config)
end

private def live_protocol(api_base : String? = nil) : CrystalLLM::Protocols::Gemini::LiveTranscription
  CrystalLLM::Protocols::Gemini::LiveTranscription.new(configure_live(api_base))
end

# A PCM WAV file holding *data*.
private def wav(data : Bytes, *, sample_rate : Int32 = 8000, channels : Int32 = 1, bits : Int32 = 16,
                encoding : Int32 = 1) : Bytes
  padding = data.size % 2
  io = IO::Memory.new
  io << "RIFF"
  io.write_bytes((36 + data.size + padding).to_u32, IO::ByteFormat::LittleEndian)
  io << "WAVE" << "fmt "
  io.write_bytes(16_u32, IO::ByteFormat::LittleEndian)
  io.write_bytes(encoding.to_u16, IO::ByteFormat::LittleEndian)
  io.write_bytes(channels.to_u16, IO::ByteFormat::LittleEndian)
  io.write_bytes(sample_rate.to_u32, IO::ByteFormat::LittleEndian)
  io.write_bytes((sample_rate * channels * bits // 8).to_u32, IO::ByteFormat::LittleEndian)
  io.write_bytes((channels * bits // 8).to_u16, IO::ByteFormat::LittleEndian)
  io.write_bytes(bits.to_u16, IO::ByteFormat::LittleEndian)
  io << "data"
  io.write_bytes(data.size.to_u32, IO::ByteFormat::LittleEndian)
  io.write(data)
  io.write_byte(0_u8) if padding == 1
  io.to_slice
end

# 3.7 seconds of mono 16-bit audio at 8 kHz.
private def speech : Bytes
  wav(Bytes.new(59_200) { |index| (index % 251).to_u8 })
end

# Yields the path of a WAV file holding *content*, and returns what the block
# returns.
private def with_wav(content : Bytes = speech, & : String -> T) : T forall T
  file = File.tempfile("live-transcription", ".wav") { |io| io.write(content) }
  begin
    yield file.path
  ensure
    file.delete
  end
end

# Transcribes against a server whose first frame is *event*, and returns the
# error raised.
private def stream_error(event : String, *, redact : Bool = false) : CrystalLLM::Error
  error = nil
  with_live_server([event]) do |_server, api_base|
    configure_live(api_base)
    CrystalLLM.config.redact_error_messages = redact
    error = expect_raises(CrystalLLM::Error) do
      with_wav { |path| CrystalLLM.transcribe(path, model: MODEL, provider: :gemini) { |_chunk| } }
    end
  end
  error.not_nil!
end

# Waits, for at most two seconds, until the block answers true.
private def eventually(& : -> Bool) : Nil
  200.times do
    return if yield
    sleep 10.milliseconds
  end
  fail "the condition never held"
end

describe CrystalLLM::Protocols::Gemini::LiveTranscription do
  it "keeps partial text separate and waits for generation completion before returning final text and usage" do
    with_live_server(EVENTS) do |server, api_base|
      configure_live(api_base)
      chunks = [] of CrystalLLM::TranscriptionChunk

      result = with_wav { |path| CrystalLLM.transcribe(path, model: MODEL, provider: :gemini) { |chunk| chunks << chunk } }

      result.text.should eq("Hello.")
      result.duration.should eq(3.7)
      result.words.should be_nil
      result.model.should eq(MODEL)
      result.tokens.input.should eq(12)
      result.tokens.output.should eq(2)
      chunks.map(&.type).should eq([CrystalLLM::TranscriptionChunk::PARTIAL, CrystalLLM::TranscriptionChunk::DELTA,
                                    CrystalLLM::TranscriptionChunk::DONE])
      chunks.compact_map(&.delta).join.should eq(result.text)
      chunks.first.text.should eq("Hel")
      chunks.last.text.should eq("Hello.")
      chunks.last.raw.should eq(JSON.parse(EVENTS.last))
      server.openings.size.should eq(1)
    end
  end

  it "does not mark an input transcript complete when its generation boundary never arrives" do
    with_live_server(EVENTS[0...-1], hang_up: true) do |_server, api_base|
      configure_live(api_base)
      chunks = [] of CrystalLLM::TranscriptionChunk

      expect_raises(CrystalLLM::ConnectionError, /before generation completed/) do
        with_wav { |path| CrystalLLM.transcribe(path, model: MODEL, provider: :gemini) { |chunk| chunks << chunk } }
      end
      chunks.any?(&.done?).should be_false
      chunks.map(&.type).should eq([CrystalLLM::TranscriptionChunk::PARTIAL, CrystalLLM::TranscriptionChunk::DELTA])
    end
  end

  it "returns the transcript and usage when frames follow generation completion" do
    protocol = live_protocol
    events = (EVENTS + [TRAILING]).map { |event| JSON.parse(event) }
    audio = CrystalLLM::Transcription::WavAudio.new(speech)

    result = protocol.parse_transcription_events(events, audio: audio, model: MODEL)

    result.text.should eq("Hello.")
    result.tokens.input.should eq(93)
    result.tokens.output.should eq(10)
  end

  it "returns the transcript when the server keeps sending after generation completion" do
    with_live_server(EVENTS + [TRAILING]) do |_server, api_base|
      configure_live(api_base)

      result = with_wav { |path| CrystalLLM.transcribe(path, model: MODEL, provider: :gemini) }

      result.text.should eq("Hello.")
    end
  end

  it "supports returning a completed Live transcript without a consumer block" do
    with_live_server(EVENTS) do |_server, api_base|
      configure_live(api_base)

      with_wav { |path| CrystalLLM.transcribe(path, model: MODEL, provider: :gemini) }
        .text.should eq("Hello.")
    end
  end

  it "preserves provider errors and consumer exceptions without starting a second connection" do
    with_live_server([%({"error":{"message":"Unsupported configuration"}})]) do |server, api_base|
      configure_live(api_base)

      expect_raises(CrystalLLM::Error, /Unsupported configuration/) do
        with_wav { |path| CrystalLLM.transcribe(path, model: MODEL, provider: :gemini) }
      end
      server.openings.size.should eq(1)
    end

    with_live_server(EVENTS) do |server, api_base|
      configure_live(api_base)

      expect_raises(Exception, "consumer stopped") do
        with_wav do |path|
          CrystalLLM.transcribe(path, model: MODEL, provider: :gemini) { raise "consumer stopped" }
        end
      end
      server.openings.size.should eq(1)
    end
  end

  describe "provider error events" do
    it "redacts provider error text while keeping provider_message and provider" do
      error = stream_error(%({"error":{"message":"Secret account or audio detail"}}), redact: true)

      error.class.should eq(CrystalLLM::Error)
      error.message.should eq("gemini returned an error")
      error.provider.should eq("gemini")
      error.provider_message.should eq("Secret account or audio detail")
    end

    it "surfaces provider error text and provider metadata when redaction is disabled" do
      error = stream_error(%({"error":{"message":"Unsupported configuration"}}))

      error.class.should eq(CrystalLLM::Error)
      error.message.should eq("Unsupported configuration")
      error.provider.should eq("gemini")
      error.provider_message.should eq("Unsupported configuration")
    end

    it "uses the fallback message when the error event has no text" do
      [%({"error":{}}), %({"error":{"code":3}})].each do |event|
        error = stream_error(event, redact: true)

        error.class.should eq(CrystalLLM::Error)
        error.message.should eq("Google Live transcription failed")
        error.provider.should eq("gemini")
        error.provider_message.should be_nil
      end
    end
  end

  it "sends complete PCM frames between explicit activity boundaries and preserves every input byte" do
    with_live_server([] of String) do |server, api_base|
      protocol = live_protocol(api_base)
      data = ("ab" * 2000).to_slice
      sample = CrystalLLM::Transcription::WavAudio.new(wav(data, sample_rate: 11_025))

      CrystalLLM::Transport::WebsocketConnection.open(protocol.transcription_websocket_url,
        headers: {} of String => String, config: protocol.config) do |socket|
        protocol.send_transcription_audio(socket, sample)
        eventually { !server.frames.empty? && !server.frames.last.dig?("realtimeInput", "activityEnd").nil? }
      end

      frames = server.frames
      frames.first.should eq(JSON.parse(%({"realtimeInput":{"activityStart":{}}})))
      frames.last.should eq(JSON.parse(%({"realtimeInput":{"activityEnd":{}}})))
      audio = frames[1...-1].map(&.["realtimeInput"]["audio"])
      audio.map(&.["mimeType"].as_s).uniq.should eq(["audio/pcm;rate=11025"])
      chunks = audio.map { |part| Base64.decode(part["data"].as_s) }
      chunks.map(&.size).should eq([2204, 1796])
      chunks.all?(&.size.even?).should be_true
      chunks.reduce(Bytes.empty) { |joined, chunk| joined + chunk }.should eq(data)
    end
  end

  it "waits for setupComplete before sending any audio" do
    with_live_server(EVENTS, setup_delay: 100.milliseconds) do |server, api_base|
      configure_live(api_base)

      with_wav { |path| CrystalLLM.transcribe(path, model: MODEL, provider: :gemini) }
        .text.should eq("Hello.")

      server.frames_before_setup_complete.should eq(1)
      server.frames.first["setup"]?.should_not be_nil
      server.frames[1].should eq(JSON.parse(%({"realtimeInput":{"activityStart":{}}})))
      server.frames.last.should eq(JSON.parse(%({"realtimeInput":{"activityEnd":{}}})))
      server.frames.size.should eq(1 + 1 + 37 + 1)
    end
  end

  it "sends no audio to a connection that ends before its setup completes" do
    with_live_server([] of String, hang_up: true) do |server, api_base|
      configure_live(api_base)

      expect_raises(CrystalLLM::Error, /closed before outgoing messages finished/) do
        with_wav { |path| CrystalLLM.transcribe(path, model: MODEL, provider: :gemini) }
      end
      server.frames.size.should eq(1)
    end
  end

  it "opens the Live service with the provider's headers and describes the session first" do
    with_live_server(EVENTS) do |server, api_base|
      configure_live(api_base)

      with_wav do |path|
        CrystalLLM.transcribe(path, model: MODEL, provider: :gemini, language: %w[en fr], prompt: "Ruby",
          provider_options: {inputAudioTranscription: {profanityFilter: true}})
      end

      opening = server.openings.first
      opening.path.should eq("/ws/google.ai.generativelanguage.v1beta.GenerativeService.BidiGenerateContent")
      opening.headers["x-goog-api-key"].should eq("test")
      server.frames.first.should eq(JSON.parse(<<-JSON))
        {"setup": {
          "model": "models/gemini-3.5-transcribe-live",
          "generationConfig": {"responseModalities": ["TEXT"]},
          "inputAudioTranscription": {"languageCodes": ["en", "fr"], "customVocabulary": ["Ruby"], "profanityFilter": true},
          "realtimeInputConfig": {"automaticActivityDetection": {"disabled": true}}
        }}
        JSON
    end
  end

  it "leaves the language and the vocabulary out of a setup that names none" do
    setup = live_protocol.render_transcription_setup(model: MODEL, language: nil, prompt: nil,
      provider_options: CrystalLLM::Protocol::Payload.new)

    setup["setup"]["inputAudioTranscription"].should eq(JSON.parse("{}"))
  end

  it "rejects unsupported metadata requests and overrides before connecting" do
    with_live_server(EVENTS) do |server, api_base|
      configure_live(api_base)

      with_wav do |path|
        expect_raises(ArgumentError, /timestamps/) do
          CrystalLLM.transcribe(path, model: MODEL, provider: :gemini, timestamps: :word) { }
        end
        expect_raises(ArgumentError, /diarization/) do
          CrystalLLM.transcribe(path, model: MODEL, provider: :gemini, speaker_names: ["Speaker"]) { }
        end
        expect_raises(ArgumentError, /word timestamps/) do
          CrystalLLM.transcribe(path, model: MODEL, provider: :gemini,
            provider_options: {inputAudioTranscription: {wordTimestamp: true}}) { }
        end
        expect_raises(ArgumentError, /word timestamps/) do
          CrystalLLM.transcribe(path, model: MODEL, provider: :gemini,
            provider_options: {inputAudioTranscription: {diarization: true}})
        end
        expect_raises(ArgumentError, /manual activity boundaries/) do
          CrystalLLM.transcribe(path, model: MODEL, provider: :gemini,
            provider_options: {realtimeInputConfig: {automaticActivityDetection: {disabled: false}}})
        end
        expect_raises(ArgumentError, /does not accept format, diarization, or temperature/) do
          CrystalLLM.transcribe(path, model: MODEL, provider: :gemini, format: "text")
        end
        expect_raises(ArgumentError, /does not accept format, diarization, or temperature/) do
          CrystalLLM.transcribe(path, model: MODEL, provider: :gemini, temperature: 0.2)
        end
        expect_raises(ArgumentError, /does not accept format, diarization, or temperature/) do
          CrystalLLM.transcribe(path, model: MODEL, provider: :gemini, speaker_references: [path])
        end
      end
      server.openings.should be_empty
    end
  end

  it "rejects multiple files, stereo PCM, and incomplete sample frames before opening a socket" do
    protocol = live_protocol
    samples = Bytes.new(8, 1_u8)

    with_wav do |path|
      expect_raises(ArgumentError, /exactly one/) { protocol.transcription_audio([path, path]) }
      protocol.transcription_audio(path).data.size.should eq(59_200)
    end
    with_wav(wav(samples, channels: 2)) do |path|
      expect_raises(ArgumentError, /mono/) { protocol.transcription_audio(path) }
    end
    with_wav(wav(Bytes.new(3, 1_u8))) do |path|
      expect_raises(ArgumentError, /16-bit/) { protocol.transcription_audio(path) }
    end
    with_wav(wav(samples, bits: 8)) do |path|
      expect_raises(ArgumentError, /16-bit PCM/) { protocol.transcription_audio(path) }
    end
    with_wav(wav(samples, encoding: 3)) do |path|
      expect_raises(ArgumentError, /16-bit PCM/) { protocol.transcription_audio(path) }
    end
    with_wav(wav(Bytes.empty)) do |path|
      expect_raises(ArgumentError, /non-empty/) { protocol.transcription_audio(path) }
    end
  end

  it "uses the Vertex Live service, project model path, and global endpoint without changing Gemini URLs" do
    protocol = live_protocol
    config = CrystalLLM::Configuration.new
    config.vertexai_project_id = "test-project"
    config.vertexai_location = "global"
    vertex = CrystalLLM::Providers::VertexAI.new(config)
    dialect = CrystalLLM::Providers::VertexAI::LiveTranscription.new(vertex)
    id = "gemini-3.5-transcribe-live-preview"

    dialect.transcription_websocket_url.should eq(
      "wss://aiplatform.googleapis.com/ws/google.cloud.aiplatform.v1beta1.LlmBidiService/BidiGenerateContent")
    dialect.transcription_model_name(id).should eq(vertex.model_path(id))
    dialect.render_transcription_setup(model: id, language: nil, prompt: nil,
      provider_options: CrystalLLM::Protocol::Payload.new)["setup"]["model"].should eq(vertex.model_path(id))
    protocol.transcription_model_name(MODEL).should eq("models/#{MODEL}")
    protocol.transcription_websocket_url.should eq(
      "wss://generativelanguage.googleapis.com/ws/google.ai.generativelanguage.v1beta.GenerativeService.BidiGenerateContent")
    live_protocol("http://127.0.0.1:9/v1beta").transcription_websocket_url.should eq(
      "ws://127.0.0.1:9/ws/google.ai.generativelanguage.v1beta.GenerativeService.BidiGenerateContent")
  end
end
