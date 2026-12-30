# ported from spec/ruby_llm/protocols/gemini/compositions_spec.rb @ ruby_llm 2.3.0
require "../../spec_helper"
require "../../support/stub_server"

private MODEL   = "lyria-3-clip-preview"
private TEXT    = {text: "<instrumental>"}
private AUDIO   = {inlineData: {mimeType: "audio/mpeg", data: Base64.strict_encode("ID3 audio")}}
private OPTIONS = {model: MODEL, provider: :gemini, assume_model_exists: true}

private def protocol : CrystalLLM::Protocols::Gemini
  config = CrystalLLM.config.dup
  config.gemini_api_key = "test-key"
  CrystalLLM::Protocols::Gemini.new(CrystalLLM::Providers::Gemini.new(config))
end

private def j(value) : JSON::Any
  JSON.parse(value.to_json)
end

private def parsed(*parts) : CrystalLLM::Composition
  body = {candidates:    [{content: {parts: parts, role: "model"}, finishReason: "STOP"}],
          usageMetadata: {promptTokenCount: 10, candidatesTokenCount: 308, totalTokenCount: 318},
          modelVersion:  MODEL}
  protocol.parse_composition_response(CrystalLLM::Transport::Response.new(status: 200, body: j(body)),
    model: MODEL, duration: nil, format: nil)
end

describe CrystalLLM::Protocols::Gemini::Compositions do
  describe "#composition_url" do
    it "generates content with the model" do
      protocol.composition_url(model: MODEL).should eq("models/#{MODEL}:generateContent")
    end
  end

  describe "#render_composition_payload" do
    it "sends the prompt as the only part" do
      j(protocol.render_composition_payload("A lo-fi beat", model: MODEL))
        .should eq(j({contents: [{role: "user", parts: [{text: "A lo-fi beat"}]}]}))
    end

    it "adds reference media after the prompt" do
      image = CrystalLLM::Attachment.new(File.expand_path("../../fixtures/ruby.png", __DIR__))

      payload = protocol.render_composition_payload("A theme for this", model: MODEL, with: [image])

      j(payload)["contents"][0]["parts"].as_a.last
        .should eq(j({inline_data: {mime_type: "image/png", data: image.encoded}}))
    end

    it "names the audio format in the response format" do
      payload = protocol.render_composition_payload("A lo-fi beat", model: MODEL, format: "wav")

      payload["generationConfig"].should eq(j({responseFormat: {audio: {mimeType: "AUDIO_WAV"}}}))
    end
  end

  describe "#parse_composition_response" do
    it "reads the inline audio, the text beside it, and the usage" do
      composition = parsed(TEXT, AUDIO)

      composition.data.should eq("ID3 audio".to_slice)
      composition.model.should eq(MODEL)
      composition.format.should eq("mp3")
      composition.mime_type.should eq("audio/mpeg")
      composition.text.should eq("<instrumental>")
      composition.duration.should be_nil
      composition.tokens.input.should eq(10)
      composition.tokens.output.should eq(308)
    end

    it "leaves the text empty when the model wrote none" do
      parsed(AUDIO).text.should be_nil
    end

    it "raises when the response holds no audio" do
      expect_raises(CrystalLLM::Error, /Gemini returned no audio/) { parsed(TEXT) }
    end
  end

  describe "composing" do
    it "keeps the usage Gemini reported when it returns no audio" do
      StubServer.with("gemini") do |context, stubs|
        instrumenter = CaptureInstrumenter.new
        context.config.instrumenter = instrumenter
        stubs.on("POST", "/v1beta/models/#{MODEL}:generateContent",
          {candidates:    [{content: {role: "model", parts: [TEXT]}}],
           usageMetadata: {promptTokenCount: 10, candidatesTokenCount: 4}})

        expect_raises(CrystalLLM::Error, /no audio/) { context.compose("A lo-fi beat", **OPTIONS) }

        usage = instrumenter.events.find! { |(name, _)| name == "usage.crystal_llm" }[1]
        tokens = usage["tokens"].as(CrystalLLM::Tokens)
        {tokens.input, tokens.output}.should eq({10, 4})
      end
    end

    it "refuses a duration, which Lyria takes from the prompt" do
      StubServer.with("gemini") do |context|
        expect_raises(ArgumentError, /does not accept duration/) do
          context.compose("A lo-fi beat", **OPTIONS, duration: 30)
        end
      end
    end

    it "does not stream" do
      StubServer.with("gemini") do |context|
        expect_raises(CrystalLLM::Error, /doesn't support streaming music and sound/) do
          context.compose("A lo-fi beat", **OPTIONS) { }
        end
      end
    end
  end
end
