# ported from spec/ruby_llm/providers/xai/speech_spec.rb @ ruby_llm 2.3.0. The
# live example is replayed against a local server.

require "../../spec_helper"
require "../../support/xai_provider"

describe CrystalLLM::Providers::XAI::Speech do
  it "rejects timestamp JSON responses before starting an audio stream" do
    expect_raises(ArgumentError, /does not accept with_timestamps/) do
      XAISpec.responses.speak("Hello", model: "grok-tts", voice: "eve", format: "mp3",
        provider_options: XAISpec.json(%({"with_timestamps": true})),
        on_chunk: ->(chunk : CrystalLLM::SpeechChunk) { raise "Unexpected: #{chunk}" })
    end
  end

  it "counts the characters it is billed by" do
    XAISpec.with_server(FakeLLM::Reply.new(body: "mp3", content_type: "audio/mpeg")) do |provider, _requests|
      speech = provider.speak("Hello there", model: XAISpec.model("grok-tts"), voice: nil, format: nil)

      speech.tokens.characters.should eq(11)
    end
  end

  it "renders the model-less text-to-speech payload" do
    protocol = XAISpec.responses

    protocol.speech_url(model: "grok-tts").should eq("tts")
    protocol.render_speech_payload("Hello", model: "grok-tts", voice: nil, format: nil).should eq(
      XAISpec.json(%({"text": "Hello", "language": "auto"})))
    protocol.render_speech_payload("Hello", model: "grok-tts", voice: "rex", format: "wav",
      provider_options: XAISpec.json(%({"language": "en", "output_format": {"sample_rate": 24000}}))).should eq(
      XAISpec.json(%({"text": "Hello", "voice_id": "rex", "language": "en",
                      "output_format": {"codec": "wav", "sample_rate": 24000}})))
  end

  it "returns the audio with the default voice and format" do
    response = CrystalLLM::Transport::Response.new(status: 200, body: JSON::Any.new("ID3 audio"))

    speech = XAISpec.responses.parse_speech_response(response, model: "grok-tts", voice: nil, format: nil)

    speech.data.should eq("ID3 audio".to_slice)
    speech.voice.should eq("eve")
    speech.format.should eq("mp3")
  end

  it "counts the characters it is billed by" do
    XAISpec.with_server(FakeLLM::Reply.new(body: "mp3", content_type: "audio/mpeg")) do |provider, _requests|
      speech = provider.speak("Hello there", model: XAISpec.model("grok-tts"), voice: nil, format: nil)

      speech.tokens.characters.should eq(11)
    end
  end

  it "streams speech and retains the complete audio through the public API" do
    reply = FakeLLM::Reply.new(body: "ID3 streamed audio", content_type: "audio/mpeg")

    XAISpec.with_server(reply) do |provider, requests|
      chunks = [] of CrystalLLM::SpeechChunk
      speech = provider.speak("Ruby makes it easy.", model: XAISpec.model("grok-tts"), voice: "eve",
        format: "mp3") { |chunk| chunks << chunk }

      chunks.should_not be_empty
      String.build { |io| chunks.each { |chunk| io.write(chunk.data) } }.should eq("ID3 streamed audio")
      speech.to_blob.should eq("ID3 streamed audio".to_slice)
      speech.mime_type.should eq("audio/mpeg")
      requests.first.resource.should eq("/v1/tts")
      JSON.parse(requests.first.body).should eq(JSON.parse(%({"text": "Ruby makes it easy.", "voice_id": "eve",
        "language": "auto", "output_format": {"codec": "mp3"}})))
    end
  end
end
