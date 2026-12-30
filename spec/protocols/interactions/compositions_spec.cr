# ported from spec/ruby_llm/protocols/interactions/compositions_spec.rb @ ruby_llm 2.3.0
#
# The usage tracker ruby_llm doubles is read from the usage event of a
# request to a local server.
require "../../spec_helper"
require "../../support/stub_server"
require "../../support/vertexai_provider"

private MODEL = "lyria-3-clip-preview"

private TEXTS = [
  {content: [{text: "<instrumental>", type: "text"}], type: "model_output"},
  {content: [{text: "Caption: A bright ukulele jingle.\nBPM: 128.0", type: "text"}], type: "model_output"},
]

private AUDIO = {content: [{data: Base64.strict_encode("ID3 audio"), mime_type: "audio/mpeg", type: "audio"}],
                 type:    "model_output"}

private def j(value) : JSON::Any
  JSON.parse(value.to_json)
end

private def completed(steps : Array(JSON::Any) = [j(TEXTS[0]), j(TEXTS[1]), j(AUDIO)], **fields)
  {status: "completed", service_tier: "standard", object: "interaction", steps: steps}.merge(fields)
end

private def protocol(config : CrystalLLM::Configuration? = nil) : CrystalLLM::Protocols::Interactions
  unless config
    config = CrystalLLM.config.dup
    config.gemini_api_key = "test"
  end
  CrystalLLM::Protocols::Interactions.new(CrystalLLM::Providers::Gemini.new(config),
    CrystalLLM::Model.default(MODEL, "gemini"))
end

private def parsed(body) : CrystalLLM::Composition
  protocol.parse_composition_response(CrystalLLM::Transport::Response.new(status: 200, body: j(body)),
    model: MODEL, duration: nil, format: nil)
end

private def usage_event(instrumenter : CaptureInstrumenter)
  instrumenter.events.find! { |(name, _)| name == "usage.crystal_llm" }[1]
end

describe CrystalLLM::Protocols::Interactions::Compositions do
  describe "#render_composition_payload" do
    it "sends an unstored interaction with the prompt" do
      j(protocol.render_composition_payload("A lo-fi beat", model: MODEL))
        .should eq(j({model: MODEL, store: false, input: [{type: "text", text: "A lo-fi beat"}]}))
    end

    it "puts reference media before the prompt and names the audio format" do
      image = CrystalLLM::Attachment.new(File.expand_path("../../fixtures/ruby.png", __DIR__))

      payload = protocol.render_composition_payload("A theme for this", model: MODEL, with: [image], format: "wav")

      payload["input"].as_a.map(&.["type"]).should eq(%w[image text])
      payload["response_format"].should eq(j({type: "audio", mime_type: "audio/wav"}))
    end
  end

  describe "#parse_composition_response" do
    it "reads the audio step and joins the text steps" do
      composition = parsed(completed(model: MODEL))

      composition.data.should eq("ID3 audio".to_slice)
      composition.model.should eq(MODEL)
      composition.format.should eq("mp3")
      composition.text.should eq("<instrumental>\nCaption: A bright ukulele jingle.\nBPM: 128.0")
    end

    it "names the requested model when the interaction does not" do
      parsed(completed).model.should eq(MODEL)
    end

    it "leaves the text empty when the interaction holds only audio" do
      parsed(completed([j(AUDIO)])).text.should be_nil
    end

    it "keeps the reported usage when the interaction returned no audio" do
      StubServer.with("gemini") do |context, stubs|
        instrumenter = CaptureInstrumenter.new
        context.config.instrumenter = instrumenter
        stubs.on("POST", "/v1beta/interactions", completed([j(TEXTS[0])], usage: {total_input_tokens: 10}))

        expect_raises(CrystalLLM::Error, /no audio/) { protocol(context.config).compose("A lo-fi beat", model: MODEL) }

        usage_event(instrumenter)["tokens"].as(CrystalLLM::Tokens).input.should eq(10)
      end
    end

    it "raises when the interaction returned no audio" do
      expect_raises(CrystalLLM::Error, /Gemini returned no audio/) { parsed(completed([] of JSON::Any)) }
    end
  end

  describe "#compose" do
    it "asks for the API revision that returns the audio" do
      StubServer.with("gemini") do |context, stubs|
        request = stubs.on("POST", "/v1beta/interactions", completed(model: MODEL))

        composition = protocol(context.config).compose("A lo-fi beat", model: MODEL)

        request.requests.map(&.headers["Api-Revision"]).should eq(["2026-05-20"])
        composition.to_blob.should eq("ID3 audio".to_slice)
      end
    end

    it "names the model that provider options sent in its usage" do
      StubServer.with("gemini") do |context, stubs|
        sent = "lyria-3-pro-preview"
        instrumenter = CaptureInstrumenter.new
        context.config.instrumenter = instrumenter
        request = stubs.on("POST", "/v1beta/interactions", completed)

        composition = protocol(context.config).compose("A lo-fi beat", model: MODEL,
          provider_options: json_hash(%({"model": "#{sent}"})))

        request.body["model"].should eq(sent)
        usage = usage_event(instrumenter)
        usage["model"].should eq(sent)
        usage["status"].should eq("succeeded")
        composition.model.should eq(sent)
      end
    end
  end

  describe "composing on Vertex AI" do
    it "refuses a duration, which Lyria takes from the prompt" do
      CrystalLLM::Provider.register(:vertexai, CrystalLLM::Providers::VertexAI)
      context = CrystalLLM::Context.new(VertexSpec.config("http://127.0.0.1:9"))

      expect_raises(ArgumentError, /does not accept duration/) do
        context.compose("A lo-fi beat", model: MODEL, provider: :vertexai, assume_model_exists: true, duration: 30)
      end
    end
  end
end
