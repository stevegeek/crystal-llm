# ported from spec/ruby_llm/speech_streaming_spec.rb @ ruby_llm 2.3.0
#
# Not ported:
# - "buffers adapters without response metadata until the audio response is
#   validated", "uses the Faraday 1 callback with its two arguments and
#   buffered validation", "discards a failed attempt buffered by an adapter
#   without response metadata": Ruby-only, the transport always hands the
#   callback its env, so the env-less Faraday branch is gone (see
#   src/crystal_llm/protocol/binary_streaming.cr).
# - "does not treat successful JSON or HTML as binary audio": covered by
#   spec/protocol/binary_streaming_spec.cr ("raises when a successful
#   response is not audio").
# - "rejects a block for a speech protocol without streaming support":
#   covered by spec/speech_spec.cr and spec/protocol/binary_streaming_spec.cr.
#
# "streams speech from <provider>" replays ruby_llm's cassettes.
#
# ruby_llm stubs the provider hosts; here the requests go to a local server.
# "rejects JSON error responses when the adapter omits metadata" keeps its
# behaviour (a JSON error body with a successful status is raised, not
# yielded) without the env-less adapter.
require "./spec_helper"
require "./protocols/deepgram_helper"
require "./protocols/elevenlabs_helper"
require "./support/azure_provider"
require "./support/live_cassette"

private DEEPGRAM_MODEL = "aura-2-thalia-en"
private AUDIO          = Bytes[0x49, 0x44, 0x33, 0xFF, 0x00] + "audio".to_slice

# Answers with *pieces*, each flushed as its own chunk.
private def pieces(pieces : Array(String | Bytes), status : Int32 = 200, content_type : String = "audio/mpeg")
  ->(context : HTTP::Server::Context, _count : Int32) do
    context.response.status_code = status
    context.response.content_type = content_type
    pieces.each do |piece|
      context.response.write(piece.to_slice)
      context.response.flush
    end
    nil
  end
end

private def stream(base : String, max_retries : Int32 = 1, &block : CrystalLLM::SpeechChunk ->) : CrystalLLM::Speech
  config = DeepgramSpec.config(base)
  config.max_retries = max_retries
  DeepgramSpec.provider(config).speak("Hello Ruby.", model: DeepgramSpec.model(DEEPGRAM_MODEL), voice: nil,
    format: nil, &block)
end

# The path and query of a speak request, the query in any order as WebMock
# matches it.
private def speak_query(resource : String) : Hash(String, String)
  URI.parse(resource).path.should eq("/v1/speak")
  AudioSpec.query(resource).to_h
end

private def join(chunks : Array(Bytes)) : Bytes
  chunks.reduce(Bytes.empty) { |all, piece| all + piece }
end

describe CrystalLLM::Speech do
  it "yields consecutive binary chunks before the request finishes and returns the complete speech" do
    TransportSpec.with_server(pieces([AUDIO, "tail"] of String | Bytes)) do |base, requests|
      chunks = [] of Bytes

      speech = stream(base) do |chunk|
        chunk.should be_a(CrystalLLM::SpeechChunk)
        chunk.format.should eq("mp3")
        chunk.mime_type.should eq("audio/mpeg")
        chunks << chunk.to_blob
      end

      speak_query(requests.first.resource).should eq({"encoding" => "mp3", "model" => DEEPGRAM_MODEL})
      join(chunks).should eq(AUDIO + "tail".to_slice)
      speech.should be_a(CrystalLLM::Speech)
      speech.to_blob.should eq(AUDIO + "tail".to_slice)
      speech.model.should eq(DEEPGRAM_MODEL)
      speech.voice.should eq("thalia")
    end
  end

  it "never yields a split JSON error response as audio" do
    reply = pieces([%({"err_msg":), %("Too many requests"})] of String | Bytes, status: 429,
      content_type: "application/json")
    TransportSpec.with_server(reply) do |base, _requests|
      chunks = [] of CrystalLLM::SpeechChunk

      expect_raises(CrystalLLM::RateLimitError, "Too many requests") do
        stream(base, max_retries: 0) { |chunk| chunks << chunk }
      end
      chunks.should be_empty
    end
  end

  it "rejects JSON error responses delivered with a successful status" do
    reply = pieces([%({"err_msg":), %("Synthesis failed"})] of String | Bytes, content_type: "application/json")
    TransportSpec.with_server(reply) do |base, _requests|
      chunks = [] of CrystalLLM::SpeechChunk

      expect_raises(CrystalLLM::ServerError, "Synthesis failed") { stream(base) { |chunk| chunks << chunk } }
      chunks.should be_empty
    end
  end

  it "retries a failure before audio delivery without retaining its error body" do
    replies = ->(context : HTTP::Server::Context, count : Int32) do
      if count == 1
        TransportSpec.json(context, 429, %({"err_msg":"Try again"}))
      else
        context.response.content_type = "audio/mpeg"
        context.response.write(AUDIO)
      end
      nil
    end
    TransportSpec.with_server(replies) do |base, requests|
      chunks = [] of Bytes

      speech = stream(base) { |chunk| chunks << chunk.data }

      requests.size.should eq(2)
      join(chunks).should eq(AUDIO)
      speech.data.should eq(AUDIO)
      speech.crystal_llm_usage_entries.map(&.status).should eq(["failed", "succeeded"])
    end
  end

  it "preserves caller exceptions and does not retry after delivering audio" do
    TransportSpec.with_server(pieces([AUDIO] of String | Bytes)) do |base, requests|
      error = CrystalLLM::ServerError.new("Playback stopped")

      raised = expect_raises(CrystalLLM::ServerError) { stream(base, max_retries: 2) { raise error } }

      raised.should be(error)
      requests.size.should eq(1)
    end
  end

  it "forwards the block through a context and reports the complete result in instrumentation" do
    AudioSpec.with_base(FakeLLM::Reply.new(body: String.new(AUDIO), content_type: "audio/mpeg")) do |base, requests|
      CrystalLLM::Provider.register(:deepgram, CrystalLLM::Providers::Deepgram)
      events = CaptureInstrumenter.new
      context = CrystalLLM.context do |config|
        DeepgramSpec.configure(config, base)
        config.instrumenter = events
      end
      chunks = [] of Bytes

      speech = context.speak("Hello Ruby.", model: DEEPGRAM_MODEL, provider: :deepgram) { |chunk| chunks << chunk.data }

      speak_query(requests.first.resource).should eq({"encoding" => "mp3", "model" => DEEPGRAM_MODEL})
      join(chunks).should eq(speech.data)
      event = events.events.find! { |(name, _)| name == "speech.crystal_llm" }[1]
      event["streaming"].should be_true
      event["result"].as(CrystalLLM::Speech).should be(speech)
      event["audio_bytes"].should eq(AUDIO.size)
      speech.crystal_llm_usage_entries.map(&.status).should eq(["succeeded"])
    end
  end

  {
    {"deepgram", "aura-2-thalia-en", nil},
    {"elevenlabs", "eleven_flash_v2_5", nil},
    {"mistral", "voxtral-mini-tts-latest", "en_paul_neutral"},
    {"openai", "gpt-4o-mini-tts", nil},
    {"openrouter", "hexgrad/kokoro-82m", "af_bella"},
  }.each do |provider, model, voice|
    it "streams speech from #{provider}" do
      LiveCassette.with("speech_streams_speech_from_#{provider}", provider) do |context, requests|
        chunks = [] of Bytes
        speech = CrystalLLM.speak("Ruby makes it easy to build applications with streaming audio. " +
                                  "You can start listening while the rest of this sentence is generated.",
          model: model, provider: provider, voice: voice, context: context) { |chunk| chunks << chunk.data }

        requests.size.should eq(1)
        speech.to_blob.bytesize.should be > 1000
        chunks.should_not be_empty
        join(chunks).should eq(speech.to_blob.to_slice)
      end
    end
  end

  it "uses the ElevenLabs streaming endpoint with the selected voice and output format" do
    AudioSpec.with_base(FakeLLM::Reply.new(body: String.new(AUDIO), content_type: "audio/pcm")) do |base, requests|
      ElevenLabsSpec.register(base)
      chunks = [] of CrystalLLM::SpeechChunk

      speech = CrystalLLM.speak("Hello Ruby.", model: "eleven_flash_v2_5", provider: :elevenlabs, format: "pcm_24000",
        provider_options: {voice_settings: {stability: 0.4}}) { |chunk| chunks << chunk }

      requests.size.should eq(1)
      requests.first.resource.should eq("/v1/text-to-speech/JBFqnCBsd6RMkjVDRZzb/stream?output_format=pcm_24000")
      JSON.parse(requests.first.body).should eq(JSON.parse(
        %({"text": "Hello Ruby.", "model_id": "eleven_flash_v2_5", "voice_settings": {"stability": 0.4}})))
      speech.format.should eq("pcm")
      chunks.first.format.should eq("pcm")
      join(chunks.map(&.data)).should eq(AUDIO)
    end
  end

  it "streams Azure speech through the configured deployment URL" do
    AzureSpec.with_server(FakeLLM::Reply.new(body: String.new(AUDIO), content_type: "audio/mpeg")) do |base, requests|
      CrystalLLM::Provider.register(:azure, CrystalLLM::Providers::Azure)
      context = CrystalLLM.context do |config|
        config.azure_api_base = "#{base}/openai/deployments/speech?api-version=2024-10-21"
        config.azure_api_key = "test-key"
      end
      chunks = [] of Bytes

      speech = context.speak("Hello Ruby.", model: "gpt-4o-mini-tts", provider: :azure) { |chunk| chunks << chunk.data }

      requests.size.should eq(1)
      requests.first.resource.should eq("/openai/deployments/speech/audio/speech?api-version=2024-10-21")
      join(chunks).should eq(speech.data)
    end
  end
end
