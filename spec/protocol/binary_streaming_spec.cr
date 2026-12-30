# ported from spec/ruby_llm/protocol/binary_streaming_spec.rb @ ruby_llm 2.3.0.

require "../spec_helper"
require "../support/fake_provider"
require "./streaming_support"

private AUDIO = "ID3#{"audio" * 20}".to_slice

private def audio(content_type : String = "audio/mpeg") : StreamingSpec::Script
  StreamingSpec::Script.new([String.new(AUDIO[0, 40]), String.new(AUDIO[40..])], content_type: content_type)
end

private def speak(provider : FakeLLM::Provider, &block : CrystalLLM::SpeechChunk ->) : CrystalLLM::Speech
  StreamingSpecSpeech.new(provider).speak("Hello", model: "fake-tts", voice: "ash", format: "mp3", on_chunk: block)
end

private def speak(provider : FakeLLM::Provider) : CrystalLLM::Speech
  speak(provider) { |_chunk| raise "No audio should be delivered" }
end

describe CrystalLLM::Protocol::BinaryStreaming do
  before_each { FakeLLM.register }

  it "yields the audio in pieces as it arrives and returns all of it" do
    StreamingSpec.with_scripted_server([audio]) do |provider, attempts|
      chunks = [] of CrystalLLM::SpeechChunk

      speech = speak(provider) { |chunk| chunks << chunk }

      attempts.call.should eq(1)
      chunks.size.should be > 0
      chunks.map(&.data).reduce(Bytes.empty) { |all, piece| all + piece }.should eq(AUDIO)
      chunks.map(&.format).uniq.should eq(["mp3"])
      chunks.map(&.mime_type).uniq.should eq(["audio/mpeg"])
      speech.data.should eq(AUDIO)
      speech.model.should eq("fake-tts")
      speech.voice.should eq("ash")
      speech.crystal_llm_usage_entries.map(&.operation).should eq(["speech"])
    end
  end

  it "posts the speech payload to the speech endpoint" do
    reply = FakeLLM::Reply.new(body: String.new(AUDIO), content_type: "audio/mpeg; rate=24000")
    FakeLLM.with_server(reply) do |provider, requests|
      speak(provider) { |_chunk| nil }.data.should eq(AUDIO)

      requests.first.resource.should eq("/v1/speech")
      JSON.parse(requests.first.body).should eq(JSON.parse(
        %({"model":"fake-tts","input":"Hello","voice":"ash","format":"mp3"})))
      requests.first.headers["Authorization"].should eq("Bearer fake-key")
    end
  end

  it "streams a response that calls itself a stream of bytes" do
    StreamingSpec.with_scripted_server([audio("application/octet-stream")]) do |provider, _attempts|
      received = IO::Memory.new

      speech = speak(provider) { |chunk| received.write(chunk.data) }

      received.to_slice.should eq(AUDIO)
      speech.data.should eq(AUDIO)
    end
  end

  it "keeps bytes that are not text as they are" do
    bytes = Bytes[0xFF, 0x00, 0x80, 0xFE, 0x0A, 0xC3]
    reply = FakeLLM::Reply.new(body: String.new(bytes), content_type: "audio/wav")
    FakeLLM.with_server(reply) do |provider, _requests|
      received = IO::Memory.new

      speech = speak(provider) { |chunk| received.write(chunk.data) }

      received.to_slice.should eq(bytes)
      speech.data.should eq(bytes)
    end
  end

  it "returns only the audio of the attempt that succeeded" do
    scripts = [StreamingSpec::Script.new(["upstream connect error"], status: 503, content_type: "text/plain"), audio]
    StreamingSpec.with_scripted_server(scripts) do |provider, attempts|
      received = IO::Memory.new

      speech = speak(provider) { |chunk| received.write(chunk.data) }

      attempts.call.should eq(2)
      speech.data.should eq(AUDIO)
      received.to_slice.should eq(AUDIO)
    end
  end

  it "does not retry audio that was cut off after some of it was delivered" do
    scripts = [StreamingSpec::Script.new([String.new(AUDIO[0, 40])], content_type: "audio/mpeg", drop: true), audio]
    StreamingSpec.with_scripted_server(scripts) do |provider, attempts|
      received = IO::Memory.new

      expect_raises(CrystalLLM::ConnectionError) { speak(provider) { |chunk| received.write(chunk.data) } }

      attempts.call.should eq(1)
      received.to_slice.should eq(AUDIO[0, 40])
    end
  end

  [
    IO::TimeoutError.new("consumer failed"), Socket::ConnectError.new("consumer failed"),
    OpenSSL::Error.new("consumer failed"), Exception.new("consumer failed"),
  ].each do |original|
    it "reraises the same #{original.class} from the consumer without retrying" do
      StreamingSpec.with_scripted_server([audio]) do |provider, attempts|
        chunks = 0

        error = expect_raises(Exception, "consumer failed") do
          speak(provider) do |_chunk|
            chunks += 1
            raise original
          end
        end

        error.should be(original)
        chunks.should eq(1)
        attempts.call.should eq(1)
      end
    end
  end

  {"before" => {0, 2}, "after" => {1, 1}}.each do |timing, (pieces, expected_attempts)|
    it "translates a provider timeout #{timing} delivering audio, and only retries before delivery" do
      handler = ->(context : HTTP::Server::Context, _count : Int32) do
        context.response.content_type = "audio/mpeg"
        pieces.times { context.response.write(AUDIO); context.response.flush }
        sleep 2.seconds
      end
      TransportSpec.with_server(handler) do |base, requests|
        config = FakeLLM.config("#{base}/v1")
        config.max_retries = 1
        config.request_timeout = 1
        delivered = IO::Memory.new

        error = expect_raises(CrystalLLM::ConnectionError) do
          speak(FakeLLM::Provider.new(config)) { |chunk| delivered.write(chunk.data) }
        end

        error.cause.should be_a(IO::TimeoutError)
        error.timeout?.should be_true
        delivered.to_slice.should eq(pieces == 0 ? Bytes.empty : AUDIO)
        requests.size.should eq(expected_attempts)
      end
    end
  end

  it "keeps the provider's message when the request fails" do
    FakeLLM.with_server(FakeLLM.error(401, "Incorrect key")) do |provider, requests|
      error = expect_raises(CrystalLLM::UnauthorizedError) { speak(provider) }

      error.provider_message.should eq("Incorrect key")
      requests.size.should eq(1)
    end
  end

  it "reports a failure whose body is not JSON by its status, yielding nothing" do
    reply = FakeLLM::Reply.new(status: 503, body: "upstream connect error", content_type: "audio/mpeg")
    FakeLLM.with_server(reply) do |provider, requests|
      error = expect_raises(CrystalLLM::ServiceUnavailableError) { speak(provider) }

      error.provider_message.should eq("upstream connect error")
      requests.size.should eq(2)
    end
  end

  it "raises the error a JSON body reports with a successful status" do
    FakeLLM.with_server(FakeLLM.json({error: {message: "Slow down", status: 429}})) do |provider, requests|
      error = expect_raises(CrystalLLM::RateLimitError, /Slow down/) { speak(provider) }

      error.response.not_nil!.status.should eq(429)
      requests.size.should eq(2)
    end
  end

  it "raises when a successful response is not audio" do
    reply = FakeLLM::Reply.new(body: "<html>Sign in</html>", content_type: "text/html")
    FakeLLM.with_server(reply) do |provider, requests|
      error = expect_raises(CrystalLLM::Error, "Expected an audio response from the speech endpoint") do
        speak(provider)
      end

      error.response.not_nil!.status.should eq(200)
      requests.size.should eq(1)
    end
  end

  it "raises when a successful response is empty" do
    FakeLLM.with_server(FakeLLM::Reply.new(body: "", content_type: "text/plain")) do |provider, _requests|
      expect_raises(CrystalLLM::Error, "Expected an audio response from the speech endpoint") { speak(provider) }
    end
  end

  it "returns empty audio for an audio response without a body" do
    FakeLLM.with_server(FakeLLM::Reply.new(body: "", content_type: "audio/mpeg")) do |provider, _requests|
      speak(provider).data.should eq(Bytes.empty)
    end
  end

  it "says so when a protocol does not stream speech" do
    FakeLLM.with_server(FakeLLM::Reply.new(body: "", content_type: "audio/mpeg")) do |provider, requests|
      expect_raises(CrystalLLM::Error, /doesn't support streaming speech with this protocol/) do
        StreamingSpecSilentSpeech.new(provider).speak("Hello", model: "fake-tts", voice: nil, format: nil,
          on_chunk: ->(_chunk : CrystalLLM::SpeechChunk) { nil })
      end
      requests.should be_empty
    end
  end
end
