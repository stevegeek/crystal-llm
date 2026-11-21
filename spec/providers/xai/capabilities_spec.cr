# ported from spec/ruby_llm/providers/xai/capabilities_spec.rb @ ruby_llm 2.2.3.

require "../../spec_helper"
require "../../support/xai_provider"

private def modalities(text : String) : Hash(String, JSON::Any)
  JSON.parse(text).as_h
end

describe CrystalLLM::Providers::XAI::Capabilities do
  it "includes documented tool controls for Grok 4.3" do
    capabilities = CrystalLLM::Providers::XAI::Capabilities.augment(
      %w[function_calling reasoning structured_output], model_id: "grok-4.3",
      modalities: modalities(%({"input": ["text", "image"], "output": ["text"]})))

    capabilities.should contain("tool_choice")
    capabilities.should contain("parallel_tool_calls")
    capabilities.should contain("streaming")
  end

  it "does not infer tool controls for audio models" do
    capabilities = CrystalLLM::Providers::XAI::Capabilities.augment(
      [] of String, model_id: "grok-tts", modalities: modalities(%({"output": ["audio"]})))

    capabilities.should be_empty
  end

  it "does not change the source capability list" do
    original = ["function_calling"]

    CrystalLLM::Providers::XAI::Capabilities.augment(original, model_id: "grok-4.3",
      modalities: modalities(%({"output": ["text"]})))

    original.should eq(["function_calling"])
  end

  it "adds only streaming for other text models" do
    CrystalLLM::Providers::XAI::Capabilities.augment(["function_calling"], model_id: "grok-4.20",
      modalities: modalities(%({"output": ["text"]}))).should eq(%w[function_calling streaming])
  end
end
