# ported from spec/ruby_llm/transcription_websocket_spec.rb @ ruby_llm 2.2.3
#
# The upstream example replays a recorded WebSocket cassette per
# `websocket_transcription` entry (Deepgram nova-3-general, ElevenLabs
# scribe_v2_realtime with assume_model_exists). Here the local WebSocket
# server of AudioSpec sends the recorded server frames
# (spec/fixtures/websocket_cassettes, copied from upstream with the URL and
# incoming frames only) once the client finishes sending its audio.
#
# Not ported:
# - The check of the recorded outgoing frames (SHA-256 of each audio chunk):
#   spec/fixtures/ruby.wav is not copied, to keep binary data out of the
#   fixtures, so the audio is a generated WAV of the same length and format
#   (3.7 s of 24 kHz mono PCM) and its bytes cannot match the recording.
# - Recording against the live APIs.
require "./protocols/deepgram_helper"
require "./protocols/elevenlabs_helper"

private def recorded(provider : String) : JSON::Any
  JSON.parse(File.read(File.expand_path("fixtures/websocket_cassettes/transcription_#{provider}.json", __DIR__)))
end

# Replays the recorded incoming frames once *trigger* is true of a client
# text message, then hangs up.
private def replaying(fixture : JSON::Any, &trigger : JSON::Any -> Bool) : Proc(HTTP::WebSocket, String, AudioSpec::Session, Nil)
  ->(socket : HTTP::WebSocket, message : String, _session : AudioSpec::Session) do
    if trigger.call(JSON.parse(message))
      fixture["incoming"].as_a.each { |event| socket.send(event.to_json) }
      socket.close(HTTP::WebSocket::CloseCode::NormalClosure)
    end
    nil
  end
end

private def recorded_resource(fixture : JSON::Any) : String
  URI.parse(fixture["url"].as_s).request_target
end

private def register(provider : String, base : String) : Nil
  case provider
  when "deepgram"   then DeepgramSpec.register(base)
  when "elevenlabs" then ElevenLabsSpec.register(base)
  end
end

describe CrystalLLM::Transcription do
  [{provider: "deepgram", model: "nova-3-general", assume_model_exists: false,
    trigger: ->(message : JSON::Any) { message["type"]? == "CloseStream" }},
   {provider: "elevenlabs", model: "scribe_v2_realtime", assume_model_exists: true,
    trigger: ->(message : JSON::Any) { message["commit"]? == true }}].each do |entry|
    provider = entry[:provider]

    it "streams transcription through #{provider} WebSockets" do
      fixture = recorded(provider)
      trigger = entry[:trigger]
      AudioSpec.with_websocket(replaying(fixture) { |message| trigger.call(message) }) do |base, session|
        register(provider, base)
        AudioSpec.with_file(AudioSpec.wav(3.7, sample_rate: 24_000)) do |path|
          chunks = [] of CrystalLLM::TranscriptionChunk
          result = CrystalLLM.transcribe(path, model: entry[:model], provider: provider,
            assume_model_exists: entry[:assume_model_exists]) { |chunk| chunks << chunk }

          session.resources.should eq([recorded_resource(fixture)])
          result.text.not_nil!.should contain("Ruby")
          result.text.not_nil!.should contain("developer happiness")
          result.duration.not_nil!.should be > 3
          chunks.any?(&.partial?).should be_true
          chunks.compact_map(&.delta).join.should eq(result.text)
          chunks.last.done?.should be_true
          chunks.last.text.should eq(result.text)
          result.words.not_nil!.should_not be_empty
          result.crystal_llm_usage_entries.map(&.status).should eq(%w[succeeded])
        end
      end
    end
  end
end
