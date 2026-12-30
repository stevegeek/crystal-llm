# ported from spec/ruby_llm/providers/mistral/speech_spec.rb @ ruby_llm 2.3.0.

require "../../spec_helper"
require "../../support/mistral_provider"

private AUDIO = Bytes[0xFF, 0x61, 0x75, 0x64, 0x69, 0x6F]
private DELTA = {type: "speech.audio.delta", audio_data: Base64.strict_encode(AUDIO)}
private DONE  = {type: "speech.audio.done", usage: {prompt_tokens: 4, completion_tokens: 16}}
private MODEL = MistralSpec.model("voxtral-mini-tts-latest")

describe CrystalLLM::Providers::Mistral::Speech do
  describe "#stream_speech" do
    it "decodes audio events and retains completion usage" do
      MistralSpec.with_server(MistralSpec.events(DELTA, DELTA, DONE, named: true)) do |provider, requests|
        chunks = [] of CrystalLLM::SpeechChunk

        speech = provider.speak("Hello", model: MODEL, voice: "en_paul_neutral", format: nil) do |chunk|
          chunks << chunk
        end

        requests.size.should eq(1)
        requests.first.resource.should eq("/v1/audio/speech")
        JSON.parse(requests.first.body).should eq(JSON.parse(
          %({"input": "Hello", "model": "voxtral-mini-tts-latest", "voice_id": "en_paul_neutral", "stream": true})))
        chunks.map(&.data).should eq([AUDIO, AUDIO])
        chunks.map(&.format).should eq(%w[mp3 mp3])
        speech.data.should eq(AUDIO + AUDIO)
        speech.voice.should eq("en_paul_neutral")
        speech.tokens.input.should eq(4)
        speech.tokens.output.should eq(16)
      end
    end

    it "rejects an audio stream that ends before completion" do
      MistralSpec.with_server(MistralSpec.events(DELTA, named: true)) do |provider, _|
        expect_raises(CrystalLLM::ConnectionError, /before its completion event/) do
          provider.speak("Hello", model: MODEL, voice: nil, format: nil) { |_chunk| }
        end
      end
    end

    it "raises streaming provider errors without delivering them as speech" do
      body = "event: error\ndata: {\"error\":{\"message\":\"Generation failed\"}}\n\n"
      reply = FakeLLM::Reply.new(body: body, content_type: "text/event-stream")
      MistralSpec.with_server(reply) do |provider, _|
        chunks = [] of CrystalLLM::SpeechChunk

        expect_raises(CrystalLLM::Error, /Generation failed/) do
          provider.speak("Hello", model: MODEL, voice: nil, format: nil) { |chunk| chunks << chunk }
        end
        chunks.should be_empty
      end
    end
  end

  describe "#render_speech_payload" do
    it "passes the voice through without an OpenAI-style default" do
      payload = MistralSpec.chat_completions.render_speech_payload("Hello", model: "voxtral-mini-tts-latest",
        voice: "en_paul_neutral", format: nil)

      payload.should eq(CrystalLLM::Support::JSONValue.object(model: "voxtral-mini-tts-latest", input: "Hello",
        voice_id: "en_paul_neutral"))
    end

    it "names the format and merges the provider options" do
      payload = MistralSpec.chat_completions.render_speech_payload("Hello", model: "voxtral-mini-tts-latest",
        voice: nil, format: "wav", provider_options: CrystalLLM::Support::JSONValue.object(ref_audio: "abc"))

      payload.should eq(CrystalLLM::Support::JSONValue.object(model: "voxtral-mini-tts-latest", input: "Hello",
        response_format: "wav", ref_audio: "abc"))
    end
  end

  describe "#parse_speech_response" do
    it "decodes base64 audio_data from the JSON body" do
      response = MistralSpec.response({"audio_data" => Base64.strict_encode("audio bytes")})

      speech = MistralSpec.chat_completions.parse_speech_response(response, model: "voxtral-mini-tts-latest",
        voice: "en_paul_neutral", format: nil)

      String.new(speech.data).should eq("audio bytes")
      speech.format.should eq("mp3")
      speech.voice.should eq("en_paul_neutral")
    end

    it "holds no audio for a body without any" do
      speech = MistralSpec.chat_completions.parse_speech_response(MistralSpec.response({"id" => "x"}),
        model: "voxtral-mini-tts-latest", voice: nil, format: "wav")

      speech.data.should be_empty
      speech.format.should eq("wav")
    end
  end

  describe "#speak" do
    it "sends a voice sample as reference audio" do
      sample = CrystalLLM::Attachment.new(IO::Memory.new("RIFF....WAVEfmt "), filename: "ruby.wav")
      MistralSpec.with_server(FakeLLM.json({audio_data: Base64.strict_encode(AUDIO)})) do |provider, requests|
        speech = provider.speak("Hello", model: MODEL, voice: nil, voice_sample: sample, format: nil)

        body = JSON.parse(requests.first.body)
        body["ref_audio"].should eq(sample.encoded)
        body.as_h.has_key?("voice_id").should be_false
        speech.data.should eq(AUDIO)
      end
    end

    it "reads the audio of a plain response" do
      MistralSpec.with_server(FakeLLM.json({audio_data: Base64.strict_encode(AUDIO)})) do |provider, requests|
        speech = provider.speak("Hello", model: MODEL, voice: "en_paul_neutral", format: nil)

        speech.data.should eq(AUDIO)
        JSON.parse(requests.first.body).as_h.has_key?("stream").should be_false
      end
    end
  end
end
