# ported from spec/ruby_llm/providers/gpustack/chat_spec.rb @ ruby_llm 2.3.0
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
    it "leaves the prompt whole, for CrystalLLM to summarize" do
      payload = render(%({"at": 500}), max_output_tokens: 8_i64)

      payload.has_key?("truncate_prompt_tokens").should be_false
      payload.has_key?("truncation_side").should be_false
    end
  end
end
