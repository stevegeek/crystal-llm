# ported from spec/ruby_llm/providers/mistral/capabilities_spec.rb @ ruby_llm 2.3.0.

require "../../spec_helper"
require "../../support/mistral_provider"

private NO_MODALITIES = {} of String => JSON::Any

describe CrystalLLM::Providers::Mistral::Capabilities do
  describe ".augment" do
    it "includes documented structured output for Small 4 and its current alias" do
      %w[mistral-small-2603 mistral-small-latest].each do |model_id|
        capabilities = CrystalLLM::Providers::Mistral::Capabilities.augment(
          %w[function_calling reasoning vision], model_id: model_id, modalities: NO_MODALITIES)

        capabilities.should contain("structured_output")
        capabilities.should contain("tool_choice")
        capabilities.should contain("parallel_tool_calls")
      end
    end

    it "does not give document models chat structured output" do
      capabilities = CrystalLLM::Providers::Mistral::Capabilities.augment(
        ["vision"], model_id: "mistral-ocr-latest", modalities: NO_MODALITIES)

      capabilities.should eq(["vision"])
    end

    it "does not change the source capability list" do
      capabilities = %w[function_calling reasoning]

      CrystalLLM::Providers::Mistral::Capabilities.augment(capabilities, model_id: "mistral-small-latest",
        modalities: NO_MODALITIES)

      capabilities.should eq(%w[function_calling reasoning])
    end

    it "is the provider's capability augmenter" do
      CrystalLLM::Providers::Mistral.capabilities.should eq(CrystalLLM::Providers::Mistral::Capabilities)
    end
  end
end
