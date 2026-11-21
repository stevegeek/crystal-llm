# ported from spec/ruby_llm/providers/gpustack/chat_spec.rb @ ruby_llm 2.2.3
#
# ruby_llm sets these through `Chat#with_compaction`; here the options go to
# the provider as Chat hands them over.
require "../../spec_helper"
require "../../support/compatible_providers"

private def render(compaction : String? = nil, **options) : CrystalLLM::Protocol::Payload
  GPUStackSpec.provider("https://gpu.example.test/v1", "isolated-key").render([CompatSpec.user("Hello")],
    **options, tools: CompatSpec.tools, temperature: nil, model: GPUStackSpec.model,
    compaction: compaction ? json_hash(compaction) : nil)
end

describe CrystalLLM::Providers::GPUStack::Chat do
  describe "compaction" do
    it "keeps the last tokens up to the threshold" do
      payload = render(%({"at": 500}))

      payload["truncate_prompt_tokens"].should eq(500)
      payload["truncation_side"].should eq("left")
    end

    it "uses the longest prompt the model allows when an output limit leaves room to answer" do
      payload = render("{}", max_output_tokens: 8_i64)

      payload["truncate_prompt_tokens"].should eq(-1)
      payload["truncation_side"].should eq("left")
    end

    it "does not truncate with neither a threshold nor an output limit" do
      payload = nil
      log = capture_log { payload = render("{}") }

      payload.not_nil!.has_key?("truncate_prompt_tokens").should be_false
      payload.not_nil!.has_key?("truncation_side").should be_false
      log.should contain("output limit")
    end

    it "logs the options vLLM cannot apply and does not send them" do
      payload = nil
      log = capture_log do
        payload = render(%({"at": 500, "instructions": "Keep decisions.", "pause_after": true}))
      end

      log.should contain("instructions")
      payload.not_nil!.has_key?("instructions").should be_false
      payload.not_nil!.has_key?("pause_after").should be_false
    end

    it "logs nothing when every option applies" do
      capture_log { render(%({"at": 500})) }.should_not contain("truncate")
    end

    it "sends nothing without compaction" do
      payload = render

      payload.has_key?("truncate_prompt_tokens").should be_false
      payload.has_key?("truncation_side").should be_false
    end
  end
end
