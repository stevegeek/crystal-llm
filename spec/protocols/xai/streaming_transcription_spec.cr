# ported from spec/ruby_llm/protocols/xai/streaming_transcription_spec.rb @ ruby_llm 2.2.3.
# The live example is replayed against a local WebSocket
# server.

require "http/server"
require "../../spec_helper"
require "../../support/xai_provider"

private SEGMENT = %({"type": "transcript.partial", "text": "Ruby is useful.", "start": 0.0, "duration": 1.0,
  "words": [{"text": "Ruby", "start": 0.0, "end": 0.3, "speaker": 0}],
  "is_final": true, "speech_final": false, "language": "en"})

private def protocol(provider : CrystalLLM::Provider = XAISpec.provider) : XAISpec::Responses
  XAISpec.responses(XAISpec.model("grok-stt"), provider)
end

private def segment(changes : String = "{}") : JSON::Any
  JSON::Any.new(JSON.parse(SEGMENT).as_h.merge(JSON.parse(changes).as_h))
end

private def without_words(event : JSON::Any) : JSON::Any
  JSON::Any.new(event.as_h.reject("words"))
end

# A WAV file of silence: mono 16-bit PCM unless told otherwise.
private def wav(seconds : Float64 = 0.2, *, sample_rate : Int32 = 24_000, channels : Int32 = 1,
                bits_per_sample : Int32 = 16, encoding : Int32 = 1) : Bytes
  block = channels * bits_per_sample // 8
  data = Bytes.new((seconds * sample_rate).to_i * block)
  io = IO::Memory.new
  io << "RIFF"
  io.write_bytes((36 + data.size).to_u32, IO::ByteFormat::LittleEndian)
  io << "WAVEfmt "
  io.write_bytes(16_u32, IO::ByteFormat::LittleEndian)
  io.write_bytes(encoding.to_u16, IO::ByteFormat::LittleEndian)
  io.write_bytes(channels.to_u16, IO::ByteFormat::LittleEndian)
  io.write_bytes(sample_rate.to_u32, IO::ByteFormat::LittleEndian)
  io.write_bytes((sample_rate * block).to_u32, IO::ByteFormat::LittleEndian)
  io.write_bytes(block.to_u16, IO::ByteFormat::LittleEndian)
  io.write_bytes(bits_per_sample.to_u16, IO::ByteFormat::LittleEndian)
  io << "data"
  io.write_bytes(data.size.to_u32, IO::ByteFormat::LittleEndian)
  io.write(data)
  io.to_slice
end

private def audio(**options) : CrystalLLM::Transcription::WavAudio
  CrystalLLM::Transcription::WavAudio.new(wav(**options))
end

private def params(url : String) : Array({String, String})
  pairs = [] of {String, String}
  URI::Params.parse(URI.parse(url).query.to_s) { |name, value| pairs << {name, value} }
  pairs
end

# What the WebSocket server saw.
private class Session
  getter resources = [] of String
  getter headers = [] of HTTP::Headers
  getter texts = [] of String
  getter binary = IO::Memory.new
end

# Runs a WebSocket server on 127.0.0.1 that greets each connection with
# transcript.created, answers audio.done with *events* (hanging up at
# "close"), and yields its HTTP
# base URL and what it saw.
private def with_stt_server(events : Array(String), & : String, Session ->) : Nil
  session = Session.new
  handler = HTTP::WebSocketHandler.new do |socket, context|
    session.resources << context.request.resource
    session.headers << context.request.headers
    socket.on_binary { |message| session.binary.write(message) }
    socket.on_message do |message|
      session.texts << message
      if JSON.parse(message)["type"] == "audio.done"
        events.each { |event| event == "close" ? socket.close : socket.send(event) }
      end
    end
    socket.send(%({"type": "transcript.created"}))
  end
  server = HTTP::Server.new([handler])
  address = server.bind_tcp("127.0.0.1", 0)
  spawn { server.listen }
  Fiber.yield
  begin
    yield "http://127.0.0.1:#{address.port}", session
  ensure
    server.close
  end
end

describe CrystalLLM::Protocols::XAI::StreamingTranscription do
  it "deduplicates repeated finalized segments while keeping interim revisions separate" do
    segments = [] of CrystalLLM::Protocol::Payload
    chunks = [] of CrystalLLM::TranscriptionChunk
    dialect = protocol
    dialect.process_transcription_segment(segment(%({"is_final": false})), segments) { |chunk| chunks << chunk }
    dialect.process_transcription_segment(segment, segments) { |chunk| chunks << chunk }
    dialect.process_transcription_segment(segment(%({"speech_final": true})), segments) { |chunk| chunks << chunk }
    dialect.process_transcription_segment(JSON.parse(%({"type": "transcript.done", "text": "", "duration": 1.0})),
      segments) { |chunk| chunks << chunk }

    chunks.map(&.type).should eq([CrystalLLM::TranscriptionChunk::PARTIAL, CrystalLLM::TranscriptionChunk::SEGMENT])
    {chunks.first.partial?, chunks.first.text, chunks.first.delta}.should eq({true, "Ruby is useful.", nil})
    chunks.last.delta.should eq("Ruby is useful.")
    chunks.last.raw.should eq(segment)
    segments.size.should eq(1)
    segments.first["words"][0]["speaker"].should eq(0)
  end

  it "keeps an intentionally repeated phrase at a different audio position" do
    segments = [] of CrystalLLM::Protocol::Payload
    chunks = [] of CrystalLLM::TranscriptionChunk
    [without_words(segment), without_words(segment(%({"start": 2.0})))].each do |event|
      protocol.process_transcription_segment(event, segments) { |chunk| chunks << chunk }
    end

    chunks.compact_map(&.delta).join.should eq("Ruby is useful. Ruby is useful.")
    segments.map(&.["start"]).should eq([0.0, 2.0])
    segments.map(&.["end"]).should eq([1.0, 3.0])
  end

  it "derives the wire encoding and sample rate from WAV data and preserves repeated key terms" do
    form = CrystalLLM::Transport::Multipart::Form.new
    form["language"] = "en"
    form["keyterm"] = ["Ruby", "Rails"] of CrystalLLM::Transport::Multipart::Value
    form["diarize"] = true
    url = protocol.streaming_transcription_url(form, audio: audio)

    url.should start_with("wss://api.x.ai/v1/stt?")
    params(url).should eq([{"language", "en"}, {"keyterm", "Ruby"}, {"keyterm", "Rails"}, {"diarize", "true"},
                           {"encoding", "pcm"}, {"sample_rate", "24000"}, {"interim_results", "true"},
                           {"channels", "1"}, {"multichannel", "false"}])
  end

  it "retains finalized text, words, language and duration when completion contains no text" do
    segments = [protocol.parse_transcription_segment(segment)]
    completed = [JSON.parse(%({"type": "transcript.done", "text": "", "words": [], "duration": 3.7}))]
    result = protocol.build_streamed_transcription(segments, completed, model: "grok-stt", language: nil)

    {result.text, result.language, result.duration}.should eq({"Ruby is useful.", "en", 3.7})
    result.words.not_nil!.map(&.to_h).should eq(segment["words"].as_a.map(&.as_h))
  end

  it "leaves sample rates and channel counts to xAI" do
    url = protocol.streaming_transcription_url(XAISpec::Payload.new, audio: audio(sample_rate: 32_000, channels: 10))

    params(url).should contain({"sample_rate", "32000"})
    params(url).should contain({"channels", "10"})
    params(url).should contain({"multichannel", "true"})
  end

  it "takes the G.711 encodings" do
    params(protocol.streaming_transcription_url(XAISpec::Payload.new,
      audio: audio(bits_per_sample: 8, encoding: 7))).should contain({"encoding", "mulaw"})
    params(protocol.streaming_transcription_url(XAISpec::Payload.new,
      audio: audio(bits_per_sample: 8, encoding: 6))).should contain({"encoding", "alaw"})
  end

  it "rejects unsupported WAV encodings before opening a socket" do
    expect_raises(ArgumentError, /16-bit PCM or 8-bit G.711 WAV/) do
      protocol.streaming_transcription_url(XAISpec::Payload.new, audio: audio(bits_per_sample: 32, encoding: 3))
    end
  end

  it "keeps completion events separate for each audio channel and surfaces server errors" do
    segments = [] of CrystalLLM::Protocol::Payload
    completed = [] of JSON::Any
    ready = Channel(Bool).new(1)
    done = %({"type": "transcript.done", "text": "", "duration": 1.0, "channel_index": 0})
    [done, done, done.sub(%("channel_index": 0), %("channel_index": 1))].each do |event|
      protocol.process_transcription_event(JSON.parse(event), segments, completed, ready) { }
    end

    completed.map(&.["channel_index"]).should eq([0, 1])
    expect_raises(CrystalLLM::Error, "Invalid audio") do
      protocol.process_transcription_event(JSON.parse(%({"type": "error", "message": "Invalid audio"})),
        segments, completed, ready) { }
    end
  end

  it "signals readiness once, however often xAI says it is ready" do
    ready = Channel(Bool).new(1)
    created = JSON.parse(%({"type": "transcript.created"}))
    2.times do
      protocol.process_transcription_event(created, [] of CrystalLLM::Protocol::Payload, [] of JSON::Any, ready) { }
    end

    ready.receive.should be_true
  end

  it "streams transcription through the public API with typed chunks and word timing" do
    partial = %({"type": "transcript.partial", "text": "Ruby", "is_final": false, "start": 0.0, "channel_index": 0})
    final = %({"type": "transcript.partial", "text": "Ruby is developer happiness.", "is_final": true,
      "start": 0.0, "duration": 3.5, "channel_index": 0, "language": "en",
      "words": [{"text": "Ruby", "start": 0.0, "end": 0.4}]})
    done = %({"type": "transcript.done", "text": "Ruby is developer happiness.", "is_final": true, "start": 0.0,
      "duration": 3.5, "channel_index": 0, "language": "en", "words": [{"text": "Ruby", "start": 0.0, "end": 0.4}]})

    with_stt_server([partial, final, done]) do |base, session|
      provider = XAISpec.provider(XAISpec.config("#{base}/v1"))
      chunks = [] of CrystalLLM::TranscriptionChunk

      result = provider.transcribe(IO::Memory.new(wav), model: XAISpec.model("grok-stt"), language: "en",
        speaker_names: [] of String) { |chunk| chunks << chunk }

      result.text.should eq("Ruby is developer happiness.")
      result.duration.should eq(3.5)
      result.words.not_nil!.should_not be_empty
      chunks.first.partial?.should be_true
      chunks.compact_map(&.delta).join.should eq(result.text)
      chunks.last.done?.should be_true
      chunks.last.text.should eq(result.text)
      result.crystal_llm_usage_entries.map(&.status).should eq(["succeeded"])

      resource = session.resources.first
      resource.should start_with("/v1/stt?")
      params(resource).should eq([{"model", "grok-voice-transcribe-2.0"}, {"language", "en"}, {"diarize", "true"},
                                  {"encoding", "pcm"}, {"sample_rate", "24000"}, {"interim_results", "true"},
                                  {"channels", "1"}, {"multichannel", "false"}])
      session.headers.first["Authorization"].should eq("Bearer test-key")
      session.binary.size.should eq(audio.data.size)
      session.texts.should eq([%({"type":"audio.done"})])
    end
  end

  it "raises when the connection ends before the final transcript, or on a server error" do
    with_stt_server([%({"type": "transcript.partial", "text": "Ruby", "is_final": false}), "close"]) do |base, _session|
      provider = XAISpec.provider(XAISpec.config("#{base}/v1"))

      expect_raises(CrystalLLM::Error, "xAI transcription ended before its final transcript") do
        provider.transcribe(IO::Memory.new(wav(0.05)), model: XAISpec.model("grok-stt"), language: nil) { }
      end
    end
    with_stt_server([%({"type": "error", "message": "Invalid audio"})]) do |base, _session|
      provider = XAISpec.provider(XAISpec.config("#{base}/v1"))

      expect_raises(CrystalLLM::Error, "Invalid audio") do
        provider.transcribe(IO::Memory.new(wav(0.05)), model: XAISpec.model("grok-stt"), language: nil) { }
      end
    end
  end

  it "needs the audio file in the form" do
    expect_raises(KeyError) { protocol.stream_transcription(XAISpec::Payload.new, model: "grok-stt") { } }
  end
end
