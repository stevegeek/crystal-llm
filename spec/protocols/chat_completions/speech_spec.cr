# ported from spec/ruby_llm/protocols/chat_completions/speech_spec.rb @ ruby_llm 2.3.0.

require "../../spec_helper"
require "../../support/openai_provider"

private def protocol : CrystalLLM::Protocols::ChatCompletions
  OpenAISpec.chat_completions
end

describe CrystalLLM::Protocols::ChatCompletions::Speech do
  describe "#render_speech_payload" do
    it "renders a minimal OpenAI speech payload" do
      payload = protocol.render_speech_payload("Hello", model: "gpt-4o-mini-tts", voice: nil, format: nil)

      payload.should eq(JSON.parse(%({"model": "gpt-4o-mini-tts", "input": "Hello", "voice": "alloy"})).as_h)
    end

    it "renders OpenAI speech options" do
      payload = protocol.render_speech_payload("Hello", model: "gpt-4o-mini-tts", voice: "nova", format: "wav",
        provider_options: JSON.parse(
          %({"instructions": "Speak warmly.", "speed": 1.2, "stream_format": "audio"})).as_h)

      payload.should eq(JSON.parse(%({"model": "gpt-4o-mini-tts", "input": "Hello", "voice": "nova",
        "response_format": "wav", "instructions": "Speak warmly.", "speed": 1.2, "stream_format": "audio"})).as_h)
    end
  end

  describe "#parse_speech_response" do
    it "wraps binary audio in a Speech object" do
      response = OpenAISpec.response("audio bytes")

      speech = protocol.parse_speech_response(response, model: "gpt-4o-mini-tts", voice: nil, format: nil)

      speech.should be_a(CrystalLLM::Speech)
      speech.to_blob.should eq("audio bytes".to_slice)
      speech.model.should eq("gpt-4o-mini-tts")
      speech.voice.should eq("alloy")
      speech.format.should eq("mp3")
      speech.mime_type.should eq("audio/mpeg")
    end
  end

  describe "#speak" do
    it "counts the characters sent, which per-character speech models bill" do
      reply = FakeLLM::Reply.new(body: "audio bytes", content_type: "audio/mpeg")

      OpenAISpec.with_server(reply) do |provider, requests|
        speech = provider.speak("Héllo there", model: OpenAISpec.model("tts-1"), voice: nil, format: nil)

        speech.tokens.characters.should eq(11)
        speech.to_blob.should eq("audio bytes".to_slice)
        requests.first.resource.should eq("/v1/audio/speech")
        JSON.parse(requests.first.body).should eq(JSON.parse(
          %({"model": "tts-1", "input": "Héllo there", "voice": "alloy"})))
      end
    end

    it "streams the audio in pieces and returns the whole of it" do
      reply = FakeLLM::Reply.new(body: "audio bytes", content_type: "audio/mpeg")

      OpenAISpec.with_server(reply) do |provider, _requests|
        pieces = [] of CrystalLLM::SpeechChunk
        speech = provider.speak("Hello", model: OpenAISpec.model("tts-1"), voice: "nova", format: "wav") do |chunk|
          pieces << chunk
        end

        String.new(pieces.flat_map(&.data.to_a).to_unsafe, pieces.sum(&.data.size)).should eq("audio bytes")
        pieces.first.format.should eq("wav")
        speech.to_blob.should eq("audio bytes".to_slice)
        speech.voice.should eq("nova")
      end
    end
  end
end
