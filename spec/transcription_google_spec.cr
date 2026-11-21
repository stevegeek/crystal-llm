# ported from spec/ruby_llm/transcription_google_spec.rb @ ruby_llm 2.2.3
#
# The upstream examples are live, one per `dedicated_transcription` and
# `live_transcription` entry (gemini, vertexai). Here they replay what
# upstream recorded:
# - Dedicated transcription: the VCR cassettes, converted to JSON under
#   spec/fixtures/cassettes/chat (responses only), served by RecordedChat.
#   Vertex AI exchanges a service account key at the server's /token, which
#   answers with the recorded OAuth response.
# - Live: the WebSocket cassettes, copied from upstream to
#   spec/fixtures/websocket_cassettes. The local WebSocket server of
#   AudioSpec answers the setup message with the first recorded frame and
#   the end of the audio with the others. Vertex AI takes its OAuth token
#   from VertexSpec's local token endpoint.
#
# Not ported:
# - The SHA-256 of each recorded audio frame: spec/fixtures/ruby.wav and
#   google-speakers.wav are not copied, to keep binary data out of the
#   fixtures, so the audio is a generated WAV of ruby.wav's length and
#   format (3.7 s of 24 kHz mono PCM). The outgoing frames are compared
#   with the recording with the audio hashes left out.
# - Recording against the live APIs.
require "./protocols/audio_helper"
require "./support/recorded_chat"
require "./support/vertexai_provider"
require "../src/crystal_llm/providers/gemini"

private DEDICATED = {"gemini" => "gemini-3.5-transcribe", "vertexai" => "gemini-3.5-transcribe-preview"}
private LIVE      = {"gemini" => "gemini-3.5-transcribe-live", "vertexai" => "gemini-3.5-transcribe-live-preview"}

# ruby.wav's length and format.
private def speech : Bytes
  AudioSpec.wav(3.7, sample_rate: 24_000)
end

# Points the global configuration at a Vertex AI served at *base*, whose
# token endpoint is at *token_base*.
private def configure_vertex(base : String, token_base : String = base) : Nil
  CrystalLLM::Provider.register(:vertexai, CrystalLLM::Providers::VertexAI)
  CrystalLLM::Providers::VertexAI::Credentials.cache.clear
  config = CrystalLLM.config
  config.max_retries = 0
  config.vertexai_project_id = "test-project"
  config.vertexai_location = "global"
  config.vertexai_api_base = "#{base}/v1beta1"
  config.vertexai_service_account_key = VertexSpec.service_account_key("#{token_base}/token")
end

# Serves cassette *name* with *provider* configured for it.
private def with_recording(provider : String, name : String, & : Array(TransportSpec::Request) ->) : Nil
  if provider == "vertexai"
    RecordedChat.with_server(name) do |base, requests|
      configure_vertex(base)
      yield requests
    ensure
      CrystalLLM::Providers::VertexAI::Credentials.cache.clear
    end
  else
    RecordedChat.with_provider(provider, name) { |requests| yield requests }
  end
end

private def recorded(provider : String) : JSON::Any
  JSON.parse(File.read(File.expand_path("fixtures/websocket_cassettes/transcription_google_#{provider}.json", __DIR__)))
end

# Answers the setup message with the first recorded frame and the end of
# the audio with the others.
private def replaying(fixture : JSON::Any) : Proc(HTTP::WebSocket, String, AudioSpec::Session, Nil)
  incoming = fixture["incoming"].as_a
  ->(socket : HTTP::WebSocket, message : String, _session : AudioSpec::Session) do
    frame = JSON.parse(message)
    if frame["setup"]?
      socket.send(incoming.first.to_json)
    elsif frame.dig?("realtimeInput", "activityEnd")
      incoming.skip(1).each { |event| socket.send(event.to_json) }
    end
    nil
rescue IO::Error
  nil
  end
end

# A client frame as upstream recorded it, without the audio: the project in
# the model path filtered and the audio data dropped.
private def comparable(frame : JSON::Any) : JSON::Any
  text = frame.to_json.gsub(%r{"projects/[^/"]+/}, %("projects/[FILTERED]/))
  value = JSON.parse(text)
  if audio = value.dig?("realtimeInput", "audio")
    audio.as_h.delete("data")
  end
  value
end

# Runs a Live session of *provider* against the recorded frames, and
# yields what the server saw.
private def with_live(provider : String, fixture : JSON::Any, & : AudioSpec::Session ->) : Nil
  AudioSpec.with_websocket(replaying(fixture)) do |base, session|
    if provider == "vertexai"
      VertexSpec.with_base(->(_context : HTTP::Server::Context, _request : TransportSpec::Request) { nil }) do |token_base, _requests|
        configure_vertex(base, token_base)
        yield session
      end
    else
      CrystalLLM::Provider.register(:gemini, CrystalLLM::Providers::Gemini)
      CrystalLLM.config.gemini_api_key = "test-key"
      CrystalLLM.config.gemini_api_base = "#{base}/v1beta"
      yield session
    end
  end
end

describe CrystalLLM::Transcription do
  DEDICATED.each do |provider, model|
    it "transcribes audio with speaker labels and word timestamps through #{provider}" do
      with_recording(provider, "transcription_transcribes_audio_with_speaker_labels_and_word_timestamps_through_#{provider}") do
        AudioSpec.with_file(speech) do |path|
          result = CrystalLLM.transcribe(path, model: model, provider: provider,
            language: "en-US", timestamps: :word, speaker_names: [] of String)

          result.text.not_nil!.should contain("Ruby")
          result.text.not_nil!.should contain("developer happiness")
          words = result.words.not_nil!
          words.should_not be_empty
          words.each do |word|
            word.start.should be_a(Float64)
            word.end.should be_a(Float64)
          end
          words.compact_map(&.speaker).should_not be_empty
          result.crystal_llm_usage_entries.map(&.status).should eq(["succeeded"])
        end
      end
    end

    it "distinguishes two speakers through #{provider} dedicated transcription" do
      with_recording(provider, "transcription_distinguishes_two_speakers_through_#{provider}_dedicated_transcription") do
        AudioSpec.with_file(speech) do |path|
          result = CrystalLLM.transcribe(path, model: model, provider: provider,
            timestamps: :word, speaker_names: [] of String)

          result.text.not_nil!.should match(/workshop.*thank you/im)
          words = result.words.not_nil!
          words.compact_map(&.speaker).uniq.size.should eq(2)
          words.each do |word|
            word.start.should be_a(Float64)
            word.end.should be_a(Float64)
          end
        end
      end
    end
  end

  LIVE.each do |provider, model|
    it "streams partial and final transcription through #{provider} Live" do
      fixture = recorded(provider)
      with_live(provider, fixture) do |session|
        AudioSpec.with_file(speech) do |path|
          chunks = [] of CrystalLLM::TranscriptionChunk
          result = CrystalLLM.transcribe(path, model: model, provider: provider,
            language: "en-US") { |chunk| chunks << chunk }

          result.text.not_nil!.should contain("Ruby")
          result.text.not_nil!.should contain("developer happiness")
          result.duration.not_nil!.should be > 3
          chunks.any?(&.partial?).should be_true
          chunks.compact_map(&.delta).join.should eq(result.text)
          chunks.last.done?.should be_true
          chunks.last.text.should eq(result.text)
          result.words.should be_nil
          result.crystal_llm_usage_entries.map(&.status).should eq(["succeeded"])

          session.resources.should eq([URI.parse(fixture["url"].as_s).path])
          session.texts.map { |text| comparable(JSON.parse(text)) }
            .should eq(fixture["outgoing"].as_a.map { |frame| comparable(frame) })
        end
      end
    end
  end
end
