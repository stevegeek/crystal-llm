# ported from spec/ruby_llm/image_fallbacks_spec.rb @ ruby_llm 2.3.0
#
# Not ported here, already covered by spec/image_spec.cr ("fallbacks", against
# the FakeOps provider): "takes a Model and a provider, as Chat#with_fallbacks
# does", "paints with a fallback Model as given, without looking it up again",
# "skips a fallback whose model does not exist", "raises the last error when
# every model fails", "raises an error that is not transient without trying
# the fallbacks", the three "with retries configured" examples, and "raises
# the error without fallbacks, as before".
#
# Ported below: "paints with the next model when the first is rate limited",
# kept across two real providers (OpenAI to Gemini) and through a Context, as
# upstream runs it. Upstream's CaptureInstrumenter records an event only when
# its block returns, so it sees one image event; FakeOps::Recorder records the
# failed attempt too, which is ruby_llm's documented "each attempt has its own
# image event".
#
# "reports a deprecated fallback given as a Model" raises before Gemini is
# reached, so its server records no request.
require "./spec_helper"
require "./support/fake_operations"

private OPENAI_IMAGE = "gpt-image-1"
private GEMINI_IMAGE = "gemini-2.5-flash-image"

private def reply(context : HTTP::Server::Context, reply : FakeLLM::Reply) : Nil
  TransportSpec.json(context, reply.status, reply.body, reply.headers)
end

describe CrystalLLM::Image do
  it "paints with the next model when the first is rate limited" do
    gemini_image = FakeLLM.json({candidates: [{content: {parts: [{inlineData: {mimeType: "image/png", data: "aGk="}}]},
                                               finishReason: "STOP"}],
                                 usageMetadata: {promptTokenCount: 4, candidatesTokenCount: 9}})
    openai = ->(context : HTTP::Server::Context, _count : Int32) { reply(context, FakeLLM.error(429, "Slow down")) }
    gemini = ->(context : HTTP::Server::Context, _count : Int32) { reply(context, gemini_image) }

    TransportSpec.with_server(openai) do |openai_base, openai_requests|
      TransportSpec.with_server(gemini) do |gemini_base, gemini_requests|
        CrystalLLM::Provider.register(:openai, CrystalLLM::Providers::OpenAI)
        CrystalLLM::Provider.register(:gemini, CrystalLLM::Providers::Gemini)
        CrystalLLM.config.model_registry_store = FakeOps::RegistryStore.new([
          CrystalLLM::Model.build(id: OPENAI_IMAGE, name: OPENAI_IMAGE, provider: "openai",
            capabilities: [] of String),
          CrystalLLM::Model.build(id: GEMINI_IMAGE, name: GEMINI_IMAGE, provider: "gemini",
            capabilities: [] of String),
        ])
        CrystalLLM::Models.reset!
        recorder = FakeOps::Recorder.new
        context = CrystalLLM.context do |config|
          config.openai_api_key = "test"
          config.openai_api_base = "#{openai_base}/v1"
          config.gemini_api_key = "test"
          config.gemini_api_base = "#{gemini_base}/v1beta"
          config.max_retries = 0
          config.instrumenter = recorder
        end

        image = CrystalLLM.paint("A paper boat", model: OPENAI_IMAGE, provider: :openai, context: context,
          fallbacks: [GEMINI_IMAGE])

        {image.data, image.model}.should eq({"aGk=", GEMINI_IMAGE})
        FakeOps.usage(recorder).map { |usage| {usage["provider"], usage["model"], usage["status"]} }
          .should eq([{"openai", OPENAI_IMAGE, "failed"}, {"gemini", GEMINI_IMAGE, "succeeded"}])
        recorder.named("image.crystal_llm").map(&.payload["model"]).should eq([OPENAI_IMAGE, GEMINI_IMAGE])
        openai_requests.map(&.resource).should eq(["/v1/images/generations"])
        gemini_requests.map(&.resource).should eq(["/v1beta/models/#{GEMINI_IMAGE}:generateContent"])
      end
    end
  end

  it "reports a deprecated fallback given as a Model" do
    openai = ->(context : HTTP::Server::Context, _count : Int32) { reply(context, FakeLLM.error(429, "Slow down")) }
    gemini = ->(context : HTTP::Server::Context, _count : Int32) { reply(context, FakeLLM.json({candidates: [] of String})) }

    TransportSpec.with_server(openai) do |openai_base, _requests|
      TransportSpec.with_server(gemini) do |gemini_base, gemini_requests|
        CrystalLLM::Provider.register(:openai, CrystalLLM::Providers::OpenAI)
        CrystalLLM::Provider.register(:gemini, CrystalLLM::Providers::Gemini)
        context = CrystalLLM.context do |config|
          config.openai_api_key = "test"
          config.openai_api_base = "#{openai_base}/v1"
          config.gemini_api_key = "test"
          config.gemini_api_base = "#{gemini_base}/v1beta"
          config.max_retries = 0
          config.model_deprecation_behavior = "raise"
        end
        retiring = CrystalLLM::Model.build(id: GEMINI_IMAGE, name: GEMINI_IMAGE, provider: "gemini",
          metadata: json_hash(%({"shutdown_date": "2999-01-01"})))

        expect_raises(CrystalLLM::DeprecationError, /#{GEMINI_IMAGE} is deprecated/) do
          CrystalLLM.paint("A paper boat", model: OPENAI_IMAGE, provider: :openai, context: context,
            assume_model_exists: true, fallbacks: [retiring])
        end
        gemini_requests.should be_empty
      end
    end
  end
end
